import Foundation
import Testing
@testable import FlowSound

@Test func appleScriptMusicAdaptersDeclareOfficialAbsoluteVolumeCapabilities() {
    let appleMusicAdapter = AppleScriptMusicControlAdapter(player: .appleMusic)
    let spotifyAdapter = AppleScriptMusicControlAdapter(player: .spotify)

    #expect(appleMusicAdapter.descriptor.supportLevel == .official)
    #expect(appleMusicAdapter.descriptor.capabilities.playbackState == .native)
    #expect(appleMusicAdapter.descriptor.capabilities.volumeControl == .absolute)
    #expect(appleMusicAdapter.descriptor.bundleIdentifiers == ["com.apple.Music", "com.apple.iTunes"])

    #expect(spotifyAdapter.descriptor.supportLevel == .official)
    #expect(spotifyAdapter.descriptor.capabilities.playbackState == .native)
    #expect(spotifyAdapter.descriptor.capabilities.volumeControl == .absolute)
    #expect(spotifyAdapter.descriptor.bundleIdentifiers == ["com.spotify.client"])
}

@Test func neteaseAdapterDeclaresExperimentalPlaybackOnlyCapabilities() {
    let adapter = NeteaseCloudMusicControlAdapter()

    #expect(adapter.descriptor.supportLevel == .experimental)
    #expect(adapter.descriptor.displayName == "Netease Cloud Music")
    #expect(adapter.descriptor.capabilities.playbackState == .menuState)
    #expect(adapter.descriptor.capabilities.volumeControl == .unavailable)
    #expect(adapter.descriptor.bundleIdentifiers == ["com.netease.163music"])
}

@Test func neteasePlaybackStateSupportsEnglishAndChineseMenuTitles() {
    #expect(NeteaseCloudMusicControlAdapter.playbackState(forMenuItemTitle: "Pause") == .playing)
    #expect(NeteaseCloudMusicControlAdapter.playbackState(forMenuItemTitle: "暂停") == .playing)
    #expect(NeteaseCloudMusicControlAdapter.playbackState(forMenuItemTitle: "Play") == .paused)
    #expect(NeteaseCloudMusicControlAdapter.playbackState(forMenuItemTitle: "播放") == .paused)
}

@Test func qqMusicAdapterDeclaresExperimentalPlaybackOnlyCapabilities() {
    let adapter = QQMusicControlAdapter()

    #expect(adapter.descriptor.supportLevel == .experimental)
    #expect(adapter.descriptor.displayName == "QQ Music")
    #expect(adapter.descriptor.capabilities.playbackState == .menuState)
    #expect(adapter.descriptor.capabilities.volumeControl == .unavailable)
    #expect(adapter.descriptor.bundleIdentifiers == ["com.tencent.QQMusicMac"])
}

@Test func qqMusicPlaybackStateSupportsEnglishAndChineseMenuTitles() {
    #expect(QQMusicControlAdapter.playbackState(forMenuItemTitle: "Pause") == .playing)
    #expect(QQMusicControlAdapter.playbackState(forMenuItemTitle: "暂停") == .playing)
    #expect(QQMusicControlAdapter.playbackState(forMenuItemTitle: "Play") == .paused)
    #expect(QQMusicControlAdapter.playbackState(forMenuItemTitle: "播放") == .paused)
}

@Test @MainActor func restoreVolumeIsPreservedWhenRestoreIsInterruptedByNewAudio() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.05
    settings.fadeOutDuration = 0.1
    settings.fadeInDuration = 0.3

    let musicAdapter = RecordingMusicAdapter(initialVolume: 21)
    let activityMonitor = TestAudioActivityMonitor()
    let service = FlowSoundService(
        settings: settings,
        musicAdapter: musicAdapter,
        activityMonitor: activityMonitor
    )

    service.enable()
    try await waitForState(.listening, in: service)
    activityMonitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)

    activityMonitor.emit(.quiet)
    try await waitForState(.restoring, in: service)

    activityMonitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)

    activityMonitor.emit(.quiet)
    try await waitForState(.listening, in: service, timeout: .seconds(3))

    let finalVolume = try await musicAdapter.currentVolume()
    #expect(finalVolume == 21)
    #expect(service.state == .listening)
}

@Test @MainActor func changingMusicPlayerClearsPendingRestoreState() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.05
    settings.fadeOutDuration = 0.1
    settings.fadeInDuration = 0.1

    let appleMusicAdapter = RecordingMusicAdapter(playerName: "Apple Music", initialVolume: 21)
    let spotifyAdapter = RecordingMusicAdapter(playerName: "Spotify", initialVolume: 70)
    let activityMonitor = TestAudioActivityMonitor()
    let service = FlowSoundService(
        settings: settings,
        musicAdapter: appleMusicAdapter,
        activityMonitor: activityMonitor
    )

    service.enable()
    try await waitForState(.listening, in: service)
    activityMonitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)

    settings.controlledMusicPlayer = .spotify
    service.updateSettings(settings, musicAdapter: spotifyAdapter)
    activityMonitor.emit(.quiet)
    try await Task.sleep(for: .milliseconds(150))

    #expect(service.state == .listening)
    #expect(try await spotifyAdapter.currentVolume() == 70)
}

@MainActor
private func waitForState(
    _ expectedState: DuckingState,
    in service: FlowSoundService,
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(25),
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + timeout
    while service.state != expectedState, ContinuousClock.now < deadline {
        try await Task.sleep(for: pollInterval)
    }
    #expect(service.state == expectedState, sourceLocation: sourceLocation)
}

private actor RecordingMusicAdapter: AbsoluteVolumeMusicControlAdapter {
    nonisolated let playerName: String
    nonisolated let descriptor: MusicControlAdapterDescriptor
    private var volume: Int
    private var state: MusicPlaybackState = .playing
    private let duckDelay: Duration
    private let ignoresCancellation: Bool
    private let gatedDuck: Bool
    private let restoreLead: Duration
    private var duckContinuation: CheckedContinuation<Void, Never>?
    private(set) var hasStartedDuck = false
    private(set) var restoredTargets: [MusicRestoreTarget] = []

    init(playerName: String = "Test Music", initialVolume: Int, duckDelay: Duration = .zero, ignoresCancellation: Bool = false, gatedDuck: Bool = false, restoreLead: Duration = .zero) {
        self.gatedDuck = gatedDuck
        self.restoreLead = restoreLead
        self.duckDelay = duckDelay
        self.ignoresCancellation = ignoresCancellation
        self.playerName = playerName
        descriptor = MusicControlAdapterDescriptor(
            id: "test.\(playerName.lowercased().replacingOccurrences(of: " ", with: "-"))",
            displayName: playerName,
            supportLevel: .official,
            bundleIdentifiers: ["test.\(playerName.lowercased().replacingOccurrences(of: " ", with: "-"))"],
            capabilities: MusicAdapterCapabilities(
                playbackState: .native,
                volumeControl: .absolute
            )
        )
        volume = initialVolume
    }

    func releaseDuck() { duckContinuation?.resume(); duckContinuation = nil }
    func instanceIdentifier() async -> Int32? { 123 }

    func currentVolume() async throws -> Int {
        volume
    }

    func playbackState() async throws -> MusicPlaybackState {
        state
    }

    func setVolume(_ volume: Int) async throws {
        self.volume = volume
    }

    func writeVolume(_ newVolume: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws -> Int {
        guard expected == volume, requiringPlayback == nil || requiringPlayback == state else { throw MusicControlAdapterError.userIntervened }
        volume = newVolume
        return volume
    }

    func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
        guard state == .playing else {
            return state == .paused && previous?.phase == .paused && volume == 0
        }
        let target = previous?.target ?? .absoluteVolume(volume)
        await report(.init(target: target, expectedVolume: volume, phase: .attenuating))
        hasStartedDuck = true
        if gatedDuck { await withCheckedContinuation { duckContinuation = $0 } }
        if ignoresCancellation { try? await Task.sleep(for: duckDelay) }
        else { try await Task.sleep(for: duckDelay) }
        volume = 0
        state = .paused
        await report(.init(target: target, expectedVolume: 0, phase: .paused))
        return true
    }

    func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws {
        guard case .absoluteVolume(let original) = progress.target, volume == 0, state == .paused else {
            throw MusicControlAdapterError.userIntervened
        }
        restoredTargets.append(progress.target)
        try await Task.sleep(for: restoreLead)
        state = .playing
        await report(.init(target: progress.target, expectedVolume: 0, phase: .resuming))
        try await Task.sleep(for: .seconds(settings.fadeInDuration))
        self.volume = original
    }

    func play() async throws {
        state = .playing
    }

    func pause() async throws {
        state = .paused
    }
}

private final class TestAudioActivityMonitor: AudioActivityMonitor, @unchecked Sendable {
    var onActivityChanged: (@MainActor (AudioActivity) -> Void)?

    private var isRunning = false
    var onStatusChanged: (@MainActor (AudioMonitorStatus) -> Void)?
    var shouldFail = false
    private(set) var startCount = 0

    func start(settings: FlowSoundSettings) async throws {
        startCount += 1
        if shouldFail { throw AudioActivityMonitorError.invalidFormat }
        isRunning = true
    }

    func stop() {
        isRunning = false
    }

    @MainActor
    func emit(_ activity: AudioActivity) {
        guard isRunning else { return }
        onActivityChanged?(activity)
    }
}

@Test @MainActor func quietDeadlineDuringDuckingStillRestores() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.1
    settings.fadeInDuration = 0.01
    let adapter = RecordingMusicAdapter(initialVolume: 35, duckDelay: .milliseconds(220))
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    monitor.emit(.quiet)
    let deadline = ContinuousClock.now + .seconds(2)
    while await adapter.restoredTargets.isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try await waitForState(.listening, in: service)
    #expect(try await adapter.currentVolume() == 35)
    #expect(await adapter.restoredTargets == [.absoluteVolume(35)])
}

@Test @MainActor func disabledPlayerChangeDoesNotReuseOldVolume() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeInDuration = 0.01
    let first = RecordingMusicAdapter(initialVolume: 21)
    let second = RecordingMusicAdapter(initialVolume: 70)
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: first, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    service.disable()
    settings.controlledMusicPlayer = .spotify
    service.updateSettings(settings, musicAdapter: second)
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await second.currentVolume() == 70)
}

@Test @MainActor func cancelledDuckCannotSetAnotherPlayersRestoreTarget() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeInDuration = 0.01
    let first = RecordingMusicAdapter(initialVolume: 21, ignoresCancellation: true, gatedDuck: true)
    let second = RecordingMusicAdapter(initialVolume: 70)
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: first, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    let enteredDeadline = ContinuousClock.now + .seconds(2)
    while await !first.hasStartedDuck, ContinuousClock.now < enteredDeadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await first.hasStartedDuck)
    settings.controlledMusicPlayer = .spotify
    service.updateSettings(settings, musicAdapter: second)
    await first.releaseDuck()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await second.currentVolume() == 70)
}

@Test @MainActor func monitorStartupFailureIsVisibleAndRetryable() async throws {
    let monitor = TestAudioActivityMonitor()
    monitor.shouldFail = true
    let service = FlowSoundService(settings: .defaults, musicAdapter: RecordingMusicAdapter(initialVolume: 30), activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    #expect(service.state == .starting)
    try await waitForState(.error(AudioActivityMonitorError.invalidFormat.localizedDescription), in: service)
    monitor.shouldFail = false
    service.retry()
    try await waitForState(.listening, in: service)
    #expect(monitor.startCount == 2)
}

@Test @MainActor func presentationAndFadeChangesDoNotRestartMonitoring() async throws {
    var settings = FlowSoundSettings.defaults
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: RecordingMusicAdapter(initialVolume: 30), activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    settings.languagePreference = .simplifiedChinese
    settings.fadeInDuration = 5
    service.updateSettings(settings)
    service.updateSettings(settings)
    #expect(monitor.startCount == 1)
}

@Test @MainActor func newQuietObservationAfterRuleChangeRestoresOwnedMusic() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeInDuration = 0.01
    let adapter = RecordingMusicAdapter(initialVolume: 43)
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    settings.watchedBundleIdentifiers = ["com.example.Replacement"]
    service.updateSettings(settings)
    let deadline = ContinuousClock.now + .seconds(2)
    while service.monitorStatus != .running, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(service.monitorStatus == .running)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await adapter.currentVolume() == 43)
}

@Test @MainActor func manualVolumeChangeRelinquishesAutomaticRestore() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    let adapter = RecordingMusicAdapter(initialVolume: 40)
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    try await adapter.setVolume(18)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await adapter.currentVolume() == 18)
    #expect(await adapter.restoredTargets.isEmpty)
    #expect(service.lastControlResult == .relinquished)
    #expect(!service.lastControlResult.isFailure)
    #expect(service.lastControlResult.diagnosticDescription == FlowSoundStrings.text(.automationRelinquished))
}

@Test @MainActor func audioInterruptingRestoreBeforePlayKeepsPauseOwnership() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeInDuration = 0.01
    let adapter = RecordingMusicAdapter(initialVolume: 47, restoreLead: .milliseconds(200))
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.restoring, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await adapter.currentVolume() == 47)
}

@Test @MainActor func monitorRecoveryNotifiesMenuObserversWithoutMusicTransition() async throws {
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: .defaults, musicAdapter: RecordingMusicAdapter(initialVolume: 20), activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    var notifications = 0
    service.onStateChanged = { _ in notifications += 1 }
    monitor.onStatusChanged?(.recovering)
    #expect(service.monitorStatus == .recovering)
    #expect(service.state == .listening)
    #expect(notifications == 1)
}

@Test @MainActor func monitorRecoveryCancelsPendingPlaybackUntilFreshQuiet() async throws {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeInDuration = 0.01
    let adapter = RecordingMusicAdapter(initialVolume: 47, restoreLead: .milliseconds(150))
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)
    defer { service.disable() }
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.restoring, in: service)
    monitor.onStatusChanged?(.recovering)
    try await waitForState(.pausedByFlowSound, in: service)
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await adapter.playbackState() == .paused)
    #expect(service.restoreDeadline == nil)
    monitor.onStatusChanged?(.running)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(try await adapter.currentVolume() == 47)
}

// This transport exercises the same duck/restore implementation as Music and Spotify.
// Only player I/O is simulated, so writes and their acknowledgements can fail separately.
private actor FalliblePlayer: AbsoluteVolumeMusicControlAdapter {
    enum Failure: Equatable { case pause, pauseAfterDelivery, fadeInAfterWrite, volumeOnly }
    nonisolated let playerName = "Music"
    nonisolated let descriptor = AppleScriptMusicControlAdapter().descriptor
    var volume: Int
    var state: MusicPlaybackState = .playing
    private(set) var playCount = 0
    private var failure: Failure?
    private var pendingPlaySamples = 0
    private let lag: Int
    private let acknowledgingState: MusicPlaybackState
    private let cleanupDelay: Duration
    private let volumeReadbacks: [Int: Int]
    private var gatedWrite: Int?
    private var writeContinuation: CheckedContinuation<Void, Never>?
    var awaitingWriteReply: Bool { writeContinuation != nil }
    func releaseWriteReply() { writeContinuation?.resume(); writeContinuation = nil }

    init(volume: Int = 60, failure: Failure? = nil, lag: Int = 0, cleanupDelay: Duration = .zero,
         volumeReadbacks: [Int: Int] = [:], gatedWrite: Int? = nil, acknowledgingState: MusicPlaybackState = .paused) {
        self.volume = volume
        self.failure = failure
        self.lag = lag
        self.acknowledgingState = acknowledgingState
        self.cleanupDelay = cleanupDelay
        self.volumeReadbacks = volumeReadbacks
        self.gatedWrite = gatedWrite
    }

    private var runningPID: Int32? = 123
    private var missingLookups = 0

    func setInstance(_ pid: Int32?, transientMisses: Int = 0) {
        runningPID = pid
        missingLookups = transientMisses
    }

    func instanceIdentifier() async -> Int32? {
        if missingLookups > 0 {
            missingLookups -= 1
            return nil
        }
        return runningPID
    }
    func currentVolume() async throws -> Int { volume }
    func setUserVolume(_ value: Int) { volume = value }
    func userSetPlayback(_ newState: MusicPlaybackState) { state = newState }
    func playbackState() async throws -> MusicPlaybackState {
        if pendingPlaySamples > 0 {
            pendingPlaySamples -= 1
            if pendingPlaySamples == 0 { state = .playing }
        }
        return state
    }

    func writeVolume(_ value: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws -> Int {
        if requiringPlayback == nil { try await Task.sleep(for: cleanupDelay) }
        guard volume == expected, requiringPlayback == nil || state == requiringPlayback else {
            throw MusicControlAdapterError.userIntervened
        }
        if requiringPlayback == nil { try failOnce(.volumeOnly) }
        volume = volumeReadbacks[value] ?? value
        if gatedWrite == value {
            gatedWrite = nil
            await withCheckedContinuation { writeContinuation = $0 }
            try Task.checkCancellation()
        }
        if value > expected { try failOnce(.fadeInAfterWrite) }
        return volume
    }

    func play() throws {
        guard state == .paused && volume == 0 else { throw MusicControlAdapterError.userIntervened }
        playCount += 1
        pendingPlaySamples = lag
        state = lag == 0 ? .playing : acknowledgingState
    }

    func pause() throws {
        guard state == .playing && volume == 0 else { throw MusicControlAdapterError.userIntervened }
        try failOnce(.pause)
        state = .paused
        try failOnce(.pauseAfterDelivery)
    }

    private func failOnce(_ point: Failure) throws {
        guard failure == point else { return }
        failure = nil
        throw BoundedProcessRunner.Failure.timedOut
    }
}

@MainActor
private func startFalliblePlayer(_ player: FalliblePlayer, fadeIn: TimeInterval = 0.05)
async throws -> (FlowSoundService, TestAudioActivityMonitor, FlowSoundSettings) {
    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 0.01
    settings.fadeOutDuration = 0.02
    settings.fadeInDuration = fadeIn
    let monitor = TestAudioActivityMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: player, activityMonitor: monitor)
    service.enable()
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    return (service, monitor, settings)
}

@Test @MainActor func failedPauseRetainsOriginalVolumeThroughRetry() async throws {
    let player = FalliblePlayer(failure: .pause)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.error(BoundedProcessRunner.Failure.timedOut.localizedDescription), in: service)
    let failure = PlayerControlResult.failed(BoundedProcessRunner.Failure.timedOut.localizedDescription)
    #expect(service.lastControlResult == failure)
    #expect(service.lastControlResult.isFailure)
    #expect(await player.volume == 0)
    #expect(service.pendingRestoreVolume == 60)
    service.retry()
    try await waitForState(.awaitingRecovery, in: service)
    #expect(service.lastControlResult == failure)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    guard case .succeeded = service.lastControlResult else {
        Issue.record("A completed recovery should clear the previous failure")
        return
    }
    #expect(await player.volume == 60)
    #expect(await player.playCount == 0)
}

@Test @MainActor func successfulPlayThenFailedFadeResumesFromAcknowledgedOrAttemptedVolume() async throws {
    let player = FalliblePlayer(failure: .fadeInAfterWrite)
    let (service, monitor, _) = try await startFalliblePlayer(player, fadeIn: 0.25)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.error(BoundedProcessRunner.Failure.timedOut.localizedDescription), in: service)
    #expect(await player.volume == 30)
    service.retry()
    try await waitForState(.awaitingRecovery, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.playCount == 1)
}

@Test @MainActor func delayedPlaybackAcknowledgementDoesNotLoseFadeIn() async throws {
    let player = FalliblePlayer(lag: 3)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.playCount == 1)
}

@Test(arguments: [false, true]) @MainActor func realFadeReinterruptionUsesLatestUserVolume(_ manualChange: Bool) async throws {
    let player = FalliblePlayer()
    let (service, monitor, _) = try await startFalliblePlayer(player, fadeIn: 0.55)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    let deadline = ContinuousClock.now + .seconds(2)
    while await player.volume == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    let partial = await player.volume
    #expect(partial > 0 && partial < 60)
    if manualChange { await player.setUserVolume(85) }
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == (manualChange ? 85 : 60))
}

@Test @MainActor func disableAndImmediateEnableCompletesVolumeOnlyRestore() async throws {
    let player = FalliblePlayer(cleanupDelay: .milliseconds(100))
    let (service, _, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    service.disable()
    service.enable()
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.state == .paused)
    #expect(await player.playCount == 0)
}

@Test @MainActor func playerSwitchFinishesPreviousVolumeRestoreBeforeNewDucking() async throws {
    let old = FalliblePlayer(cleanupDelay: .milliseconds(120))
    let new = FalliblePlayer(volume: 70)
    let (service, monitor, initialSettings) = try await startFalliblePlayer(old)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    var settings = initialSettings
    settings.controlledMusicPlayer = .spotify
    service.updateSettings(settings, musicAdapter: new)
    try await waitForState(.listening, in: service)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    #expect(await old.volume == 60)
    #expect(await old.state == .paused)
    #expect(await new.volume == 0)
}

@Test @MainActor func failedManualVolumeOnlyRecoveryCanBeRetriedWithoutPlaying() async throws {
    let player = FalliblePlayer(failure: .volumeOnly)
    let (service, _, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    service.restoreVolumeOnly()
    try await waitForState(.error(BoundedProcessRunner.Failure.timedOut.localizedDescription), in: service)
    #expect(service.pendingRestoreVolume == 60)
    service.restoreVolumeOnly()
    let deadline = ContinuousClock.now + .seconds(2)
    while service.lastControlResult.isFailure, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await player.volume == 60)
    #expect(await player.playCount == 0)
}

@Test @MainActor func newAudioDuringPlayAcknowledgementStillRestoresOriginalSlider() async throws {
    let player = FalliblePlayer(lag: 5)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    let deadline = ContinuousClock.now + .seconds(2)
    while await player.playCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    #expect(await player.state == .paused)
    monitor.emit(.active)
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.playCount == 2)
}

@Test @MainActor func userResumingPlaybackAtZeroGetsVolumeBackWithoutExtraPlay() async throws {
    let player = FalliblePlayer()
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    await player.userSetPlayback(.playing)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.playCount == 0)
}

@Test @MainActor func userPausingDuringFadeGetsVolumeBackAndStaysPaused() async throws {
    let player = FalliblePlayer()
    let (service, monitor, _) = try await startFalliblePlayer(player, fadeIn: 0.55)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    let deadline = ContinuousClock.now + .seconds(2)
    while await player.volume == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    await player.userSetPlayback(.paused)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.state == .paused)
    #expect(await player.playCount == 1)
}

@Test @MainActor func deliveredPauseWithLostAcknowledgementRestoresVolumeWithoutTakingPlaybackOwnership() async throws {
    let player = FalliblePlayer(failure: .pauseAfterDelivery)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.error(BoundedProcessRunner.Failure.timedOut.localizedDescription), in: service)
    service.retry()
    try await waitForState(.awaitingRecovery, in: service)
    monitor.emit(.active)
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.state == .paused)
    #expect(await player.playCount == 0)
}

@Test @MainActor func volumeOnlyWhileOtherAudioIsActiveDoesNotImmediatelyDuckOrPlayAgain() async throws {
    let player = FalliblePlayer(failure: .pause)
    let (service, _, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.error(BoundedProcessRunner.Failure.timedOut.localizedDescription), in: service)
    service.restoreVolumeOnly()
    try await waitForState(.listening, in: service)
    #expect(await player.volume == 60)
    #expect(await player.state == .playing)
    #expect(await player.playCount == 0)
}

@Test @MainActor func appleMusicQuantizedStepKeepsBothFadesAndPauseWorking() async throws {
    let player = FalliblePlayer(volume: 2, volumeReadbacks: [1: 0])
    var settings = FlowSoundSettings.defaults
    settings.fadeOutDuration = 0.22
    settings.fadeInDuration = 0.22
    var progress: MusicControlProgress?
    let record: MusicProgressHandler = { progress = $0 }
    #expect(try await player.duck(settings: settings, previous: nil, report: record))
    #expect(await player.volume == 0)
    #expect(await player.state == .paused)
    let paused = try #require(progress)
    #expect(paused.target == .absoluteVolume(2))
    try await player.restore(paused, settings: settings, report: record)
    #expect(await player.state == .playing)
    #expect(await player.volume == 2)
}

@Test @MainActor func onePointManualEditAfterConfirmedWriteKeepsUserVolume() async throws {
    let player = FalliblePlayer(volume: 2, volumeReadbacks: [1: 0])
    var settings = FlowSoundSettings.defaults
    settings.fadeOutDuration = 0.22
    var confirmed: MusicControlProgress?
    let fading = Task {
        try await player.duck(settings: settings, previous: nil) { confirmed = $0 }
    }
    let deadline = ContinuousClock.now + .seconds(2)
    while confirmed?.expectedVolume != 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(confirmed?.expectedVolume == 0)
    await player.setUserVolume(1)
    do {
        _ = try await fading.value
        Issue.record("The user moved the slider one point after our write")
    } catch MusicControlAdapterError.userIntervened {}
    #expect(await player.volume == 1)
    #expect(await player.state == .playing)
}

@Test @MainActor func finalVolumeIsCheckedAndCorrectedAgainstThePlayerReadback() async throws {
    let progress = MusicControlProgress(target: .absoluteVolume(30), expectedVolume: 0, phase: .resuming)
    let player = FalliblePlayer(volume: 0, volumeReadbacks: [30: 29, 31: 30])
    var settings = FlowSoundSettings.defaults
    settings.fadeInDuration = 0.02
    var lastWrite: MusicControlProgress?
    try await player.restore(progress, settings: settings) { lastWrite = $0 }
    #expect(await player.volume == 30)
    #expect(lastWrite?.expectedVolume == 30)
}

@Test @MainActor func unreachableOriginalVolumeReportsActualAndRetainsRetryTarget() async throws {
    let player = FalliblePlayer(volume: 9, volumeReadbacks: [9: 8, 10: 10])
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    let message = MusicControlAdapterError.volumeMismatch(playerName: "Music", requested: 9, observed: 10).localizedDescription
    try await waitForState(.error(message), in: service)
    #expect(await player.volume == 10)
    #expect(service.pendingRestoreVolume == 9)
}

@Test @MainActor func newInterruptionAwaitsReadbackOfAnAlreadyAppliedRoundedWrite() async throws {
    let restoringPlayer = FalliblePlayer(volume: 0, volumeReadbacks: [3: 2], gatedWrite: 3)
    var settings = FlowSoundSettings.defaults
    settings.fadeInDuration = 0.22
    settings.fadeOutDuration = 0.02
    var progress = MusicControlProgress(target: .absoluteVolume(6), expectedVolume: 0, phase: .resuming)
    let restore = Task {
        try await restoringPlayer.restore(progress, settings: settings) { progress = $0 }
    }
    let deadline = ContinuousClock.now + .seconds(2)
    while !(await restoringPlayer.awaitingWriteReply), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(await restoringPlayer.awaitingWriteReply)
    restore.cancel()
    await restoringPlayer.releaseWriteReply()
    _ = await restore.result
    #expect(progress.expectedVolume == 2)
    #expect(try await restoringPlayer.duck(settings: settings, previous: progress) { progress = $0 })
    #expect(progress.target == .absoluteVolume(6))
    try await restoringPlayer.restore(progress, settings: settings) { progress = $0 }
    #expect(await restoringPlayer.volume == 6)
}

@Test @MainActor func temporaryStoppedStateDuringPlayAcknowledgementDoesNotDiscardFade() async throws {
    let player = FalliblePlayer(lag: 4, acknowledgingState: .stopped)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.playCount == 1)
    #expect(await player.volume == 60)
    #expect(await player.state == .playing)
}

@Test @MainActor func temporaryMissingMusicProcessDoesNotDiscardAnOwnedRestore() async throws {
    let player = FalliblePlayer(volume: 42)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    await player.setInstance(123, transientMisses: 2)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.playCount == 1)
    #expect(await player.volume == 42)
}

@Test @MainActor func newPlayerProcessAfterALookupGapDoesNotReceiveOldPlaybackOrVolume() async throws {
    let player = FalliblePlayer(volume: 42)
    let (service, monitor, _) = try await startFalliblePlayer(player)
    defer { service.disable() }
    try await waitForState(.pausedByFlowSound, in: service)
    await player.setInstance(456, transientMisses: 1)
    await player.setUserVolume(18)
    monitor.emit(.quiet)
    try await waitForState(.listening, in: service)
    #expect(await player.playCount == 0)
    #expect(await player.volume == 18)
    #expect(await player.state == .paused)
}
