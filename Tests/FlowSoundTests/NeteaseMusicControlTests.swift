import Testing
@testable import FlowSound

private actor NeteaseMenu {
    private(set) var playing = true
    private(set) var volume: Int
    private(set) var actions: [NeteaseScriptCommand] = []
    private let failPause: Bool

    init(volume: Int, failPause: Bool = false) {
        self.volume = volume
        self.failPause = failPause
    }

    func changeVolume(to value: Int) { volume = value }

    func run(_ command: NeteaseScriptCommand) throws -> String {
        switch command {
        case .playbackState:
            return playing ? "暂停" : "播放"
        case .pause:
            guard playing else { return "intervened" }
            if failPause { throw MusicControlAdapterError.commandFailed(playerName: "Netease", message: "pause failed") }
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
func neteaseRepeatedInterruptionsPreserveVolume(_ originalVolume: Int) async throws {
    let menu = NeteaseMenu(volume: originalVolume)
    let adapter = NeteaseCloudMusicControlAdapter { try await menu.run($0) }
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

@Test func neteaseResumeRetainsUserVolumeChangedDuringPause() async throws {
    let menu = NeteaseMenu(volume: 60)
    let adapter = NeteaseCloudMusicControlAdapter { try await menu.run($0) }
    #expect(try await adapter.duck(settings: .defaults, previous: nil, report: { _ in }))
    await menu.changeVolume(to: 85)
    try await adapter.restore(.init(target: .playbackOnly, phase: .paused), settings: .defaults, report: { _ in })
    #expect(await menu.playing)
    #expect(await menu.volume == 85)
}

@Test func neteaseFailedPauseLeavesVolumeAndPlaybackUntouched() async {
    let menu = NeteaseMenu(volume: 60, failPause: true)
    let adapter = NeteaseCloudMusicControlAdapter { try await menu.run($0) }
    await #expect(throws: MusicControlAdapterError.self) {
        _ = try await adapter.duck(settings: .defaults, previous: nil, report: { _ in Issue.record("Claimed a failed pause") })
    }
    #expect(await menu.volume == 60)
    #expect(await menu.playing)
}

@Test func neteaseUserPlaybackRelinquishesAPreviousPause() async throws {
    let menu = NeteaseMenu(volume: 0)
    let adapter = NeteaseCloudMusicControlAdapter { try await menu.run($0) }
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

@Test @MainActor func neteaseNewInterruptionKeepsAConfirmedPlayAndRepauses() async throws {
    let menu = NeteaseMenu(volume: 60)
    let adapter = NeteaseCloudMusicControlAdapter { command in
        let result = try await menu.run(command)
        if command == .play { withUnsafeCurrentTask { $0?.cancel() } }
        return result
    }
    var progress = MusicControlProgress(target: .playbackOnly, phase: .paused)
    #expect(try await adapter.duck(settings: .defaults, previous: nil) { progress = $0 })
    // A second sound arrives immediately after the player acknowledged the command.
    try await Task { try await adapter.restore(progress, settings: .defaults) { progress = $0 } }.value
    #expect(progress.phase == .resuming)
    #expect(try await adapter.duck(settings: .defaults, previous: progress) { progress = $0 })
    #expect(progress.phase == .paused)
    #expect(await menu.actions == [.pause, .play, .pause])
    #expect(await menu.volume == 60)
}
