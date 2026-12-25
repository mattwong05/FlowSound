import Foundation
import Testing
@testable import FlowSound

private actor QQMusicMenu {
    private(set) var playing = true
    private(set) var volume: Int
    private(set) var actions: [QQMusicScriptCommand] = []
    private let failPause: Bool

    init(volume: Int, failPause: Bool = false) {
        self.volume = volume
        self.failPause = failPause
    }

    func changeVolume(to value: Int) { volume = value }

    func run(_ command: QQMusicScriptCommand) throws -> String {
        switch command {
        case .playbackState:
            return playing ? "暂停" : "播放"
        case .pause:
            guard playing else { return "intervened" }
            if failPause { throw MusicControlAdapterError.commandFailed(playerName: "QQ Music", message: "pause failed") }
            playing = false
        case .play:
            guard !playing else { return "intervened" }
            playing = true
        }
        actions.append(command)
        return "completed"
    }
}

@Test(arguments: [0, 5, 60, 100])
func qqMusicRepeatedInterruptionsPreserveVolume(_ originalVolume: Int) async throws {
    let menu = QQMusicMenu(volume: originalVolume)
    let adapter = QQMusicControlAdapter { try await menu.run($0) }
    let paused = MusicControlProgress(target: .playbackOnly, phase: .paused)
    for _ in 0..<2 {
        #expect(try await adapter.duck(settings: .defaults, previous: nil, report: { _ in }))
        #expect(try await adapter.duck(settings: .defaults, previous: paused, report: { _ in }))
        #expect(await menu.volume == originalVolume)
        try await adapter.restore(paused, settings: .defaults, report: { _ in })
        #expect(await menu.volume == originalVolume)
    }
    #expect(await menu.actions == [.pause, .play, .pause, .play])
}

@Test func qqMusicResumeRetainsUserVolumeChangedDuringPause() async throws {
    let menu = QQMusicMenu(volume: 60)
    let adapter = QQMusicControlAdapter { try await menu.run($0) }
    #expect(try await adapter.duck(settings: .defaults, previous: nil, report: { _ in }))
    await menu.changeVolume(to: 85)
    try await adapter.restore(.init(target: .playbackOnly, phase: .paused), settings: .defaults, report: { _ in })
    #expect(await menu.playing)
    #expect(await menu.volume == 85)
}

@Test func qqMusicFailedPauseLeavesVolumeAndPlaybackUntouched() async {
    let menu = QQMusicMenu(volume: 60, failPause: true)
    let adapter = QQMusicControlAdapter { try await menu.run($0) }
    await #expect(throws: MusicControlAdapterError.self) {
        _ = try await adapter.duck(settings: .defaults, previous: nil, report: { _ in Issue.record("Claimed a failed pause") })
    }
    #expect(await menu.volume == 60)
    #expect(await menu.playing)
}

@Test func qqMusicUserPlaybackRelinquishesAPreviousPause() async throws {
    let menu = QQMusicMenu(volume: 0)
    let adapter = QQMusicControlAdapter { try await menu.run($0) }
    let paused = MusicControlProgress(target: .playbackOnly, phase: .paused)
    #expect(try await adapter.duck(settings: .defaults, previous: nil, report: { _ in }))
    _ = try await menu.run(.play)
    #expect(try await !adapter.duck(settings: .defaults, previous: paused, report: { _ in }))
    await #expect(throws: MusicControlAdapterError.self) {
        try await adapter.restore(paused, settings: .defaults, report: { _ in })
    }
    #expect(await menu.actions == [.pause, .play])
    #expect(await menu.volume == 0)
}

@Test @MainActor func qqMusicNewInterruptionKeepsAConfirmedPlayAndRepauses() async throws {
    let menu = QQMusicMenu(volume: 60)
    let adapter = QQMusicControlAdapter { command in
        let result = try await menu.run(command)
        if command == .play { withUnsafeCurrentTask { $0?.cancel() } }
        return result
    }
    var progress = MusicControlProgress(target: .playbackOnly, phase: .paused)
    #expect(try await adapter.duck(settings: .defaults, previous: nil) { progress = $0 })
    try await Task { try await adapter.restore(progress, settings: .defaults) { progress = $0 } }.value
    #expect(progress.phase == .resuming)
    #expect(try await adapter.duck(settings: .defaults, previous: progress) { progress = $0 })
    #expect(progress.phase == .paused)
    #expect(await menu.actions == [.pause, .play, .pause])
    #expect(await menu.volume == 60)
}

@Test @MainActor func quietElapsedSubtractsAlreadyObservedSilence() async throws {
    final class QuietElapsedMonitor: AudioActivityMonitor {
        var onActivityChanged: (@MainActor (AudioActivity) -> Void)?
        var onQuietDetected: (@MainActor (_ elapsedQuiet: TimeInterval) -> Void)?
        var onStatusChanged: (@MainActor (AudioMonitorStatus) -> Void)?
        func start(settings: FlowSoundSettings) async throws { onStatusChanged?(.running) }
        func stop() { onStatusChanged?(.stopped) }
    }

    struct StubAdapter: MusicControlAdapter {
        let backing: QQMusicControlAdapter
        var descriptor: MusicControlAdapterDescriptor { backing.descriptor }
        var playerName: String { backing.playerName }
        func playbackState() async throws -> MusicPlaybackState { try await backing.playbackState() }
        func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
            try await backing.duck(settings: settings, previous: previous, report: report)
        }
        func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws {
            try await backing.restore(progress, settings: settings, report: report)
        }
        func play() async throws { try await backing.play() }
        func pause() async throws { try await backing.pause() }
        func instanceIdentifier() async -> Int32? { 42 }
    }

    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 1.5
    let menu = QQMusicMenu(volume: 60)
    let adapter = StubAdapter(backing: QQMusicControlAdapter { try await menu.run($0) })
    let monitor = QuietElapsedMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)

    service.enable()
    for _ in 0..<40 {
        if service.state == .listening { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(service.state == .listening)

    monitor.onActivityChanged?(.active)
    for _ in 0..<40 {
        if service.state == .pausedByFlowSound { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(service.state == .pausedByFlowSound)

    // 模拟底层已观察到 1.45s 安静，因此服务只需再等待 ~0.05s 而非完整 1.5s。
    let started = ContinuousClock.now
    monitor.onQuietDetected?(1.45)
    for _ in 0..<40 {
        if service.state == .listening { break }
        try await Task.sleep(for: .milliseconds(15))
    }
    let waited = started.duration(to: .now).components
    let waitedSeconds = Double(waited.seconds) + Double(waited.attoseconds) / 1e18
    #expect(service.state == .listening)
    #expect(waitedSeconds < 0.6)
}

@Test @MainActor func sourceIdleRestoresImmediatelyEvenWithLongQuietDuration() async throws {
    final class SourceIdleMonitor: AudioActivityMonitor {
        var onActivityChanged: (@MainActor (AudioActivity) -> Void)?
        var onQuietDetected: (@MainActor (_ elapsedQuiet: TimeInterval) -> Void)?
        var onSourceIdleDetected: (@MainActor () -> Void)?
        var onStatusChanged: (@MainActor (AudioMonitorStatus) -> Void)?
        func start(settings: FlowSoundSettings) async throws { onStatusChanged?(.running) }
        func stop() { onStatusChanged?(.stopped) }
    }

    struct StubAdapter: MusicControlAdapter {
        let backing: QQMusicControlAdapter
        var descriptor: MusicControlAdapterDescriptor { backing.descriptor }
        var playerName: String { backing.playerName }
        func playbackState() async throws -> MusicPlaybackState { try await backing.playbackState() }
        func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
            try await backing.duck(settings: settings, previous: previous, report: report)
        }
        func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws {
            try await backing.restore(progress, settings: settings, report: report)
        }
        func play() async throws { try await backing.play() }
        func pause() async throws { try await backing.pause() }
        func instanceIdentifier() async -> Int32? { 42 }
    }

    var settings = FlowSoundSettings.defaults
    settings.quietDuration = 6.0
    let menu = QQMusicMenu(volume: 60)
    let adapter = StubAdapter(backing: QQMusicControlAdapter { try await menu.run($0) })
    let monitor = SourceIdleMonitor()
    let service = FlowSoundService(settings: settings, musicAdapter: adapter, activityMonitor: monitor)

    service.enable()
    for _ in 0..<40 {
        if service.state == .listening { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    monitor.onActivityChanged?(.active)
    for _ in 0..<40 {
        if service.state == .pausedByFlowSound { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(service.state == .pausedByFlowSound)

    // 先进入 signalQuiet 的 6 秒长等待，再触发 sourceIdle，应立即恢复。
    monitor.onQuietDetected?(1.25)
    let started = ContinuousClock.now
    monitor.onSourceIdleDetected?()
    for _ in 0..<40 {
        if service.state == .listening { break }
        try await Task.sleep(for: .milliseconds(15))
    }
    let waited = started.duration(to: .now).components
    let waitedSeconds = Double(waited.seconds) + Double(waited.attoseconds) / 1e18
    #expect(service.state == .listening)
    #expect(waitedSeconds < 1.0)
}

@Test func processGainRampFollowsCosineCurveAndReversesSmoothly() {
    var ramp = ProcessGainRamp(initialGain: 1.0)
    ramp.begin(to: 0.0, duration: 0.1, sampleRate: 1_000)
    #expect(!ramp.isComplete)

    var last: Float = 1.0
    var mid: Float = 1.0
    for frame in 1...100 {
        let g = ramp.nextGain()
        #expect(g <= last + 0.0001)
        if frame == 50 { mid = g }
        last = g
    }
    #expect(abs(mid - 0.5) < 0.02)
    #expect(last == 0.0)
    #expect(ramp.isComplete)

    // Reverse halfway through fade-in without jumping.
    ramp.begin(to: 1.0, duration: 0.1, sampleRate: 1_000)
    var halfway: Float = 0.0
    for _ in 1...50 { halfway = ramp.nextGain() }
    #expect(abs(halfway - 0.5) < 0.02)

    let previousGen = ramp.generation
    ramp.begin(to: 0.0, duration: 0.05, sampleRate: 1_000)
    #expect(ramp.generation != previousGen)
    let firstReversed = ramp.nextGain()
    #expect(abs(firstReversed - halfway) < 0.05)
    for _ in 2...50 { _ = ramp.nextGain() }
    #expect(ramp.currentGain == 0.0)
    #expect(ramp.isComplete)
}
