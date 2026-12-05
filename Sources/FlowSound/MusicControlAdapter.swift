import AppKit
import Foundation

protocol MusicControlAdapter: Sendable {
    var descriptor: MusicControlAdapterDescriptor { get }
    var playerName: String { get }
    func playbackState() async throws -> MusicPlaybackState
    func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool
    func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws
    func play() async throws
    func pause() async throws
    func instanceIdentifier() async -> Int32?
    func bound(to instance: Int32) -> any MusicControlAdapter
}

extension MusicControlAdapter {
    func bound(to instance: Int32) -> any MusicControlAdapter { self }

    func instanceIdentifier() async -> Int32? {
        await runningPlayerInstance()
    }

    fileprivate func runningPlayerInstance(expectedPID: Int32? = nil) async -> Int32? {
        await MainActor.run {
            let identifiers = descriptor.bundleIdentifiers
            // LaunchServices' bundle lookup can momentarily omit a running player.
            // Consult the process we already own before looking for a new instance.
            if let expectedPID, let app = NSRunningApplication(processIdentifier: expectedPID),
               !app.isTerminated, let identifier = app.bundleIdentifier, identifiers.contains(identifier) {
                return expectedPID
            }
            return identifiers.lazy.flatMap {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0)
            }.first { !$0.isTerminated }?.processIdentifier
        }
    }

    func verifiedInstanceIdentifier() async throws -> Int32? {
        // A nil snapshot is ambiguous during LaunchServices updates. A positive
        // identity, including a genuinely different PID, is immediately conclusive.
        for _ in 0..<4 {
            if let pid = await instanceIdentifier() { return pid }
            try await Task.sleep(for: .milliseconds(35))
        }
        return await instanceIdentifier()
    }

}

typealias MusicProgressHandler = @MainActor @Sendable (MusicControlProgress) -> Void

enum MusicControlPhase: Sendable { case attenuating, paused, startingPlayback, resuming }

struct MusicControlProgress: Sendable {
    var target: MusicRestoreTarget
    var expectedVolume: Int? = nil
    // A timed out or cancelled Apple Event may already have changed the slider.
    var attemptedVolume: Int? = nil
    var phase: MusicControlPhase

    func owns(volume: Int) -> Bool { volume == expectedVolume || volume == attemptedVolume }
}

protocol AbsoluteVolumeMusicControlAdapter: MusicControlAdapter {
    func currentVolume() async throws -> Int
    func writeVolume(_ volume: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws -> Int
}

extension AbsoluteVolumeMusicControlAdapter {
    func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
        var state = try await playbackState()
        if previous?.phase == .startingPlayback, state != .playing {
            state = try await waitForPlayback(from: state)
        }
        if previous?.phase == .paused {
            let volume = try await currentVolume()
            guard state == .paused, volume == 0 else {
                throw intervention("re-duck paused state=\(state) actual=\(volume) expected=0", progress: previous)
            }
            return true
        }
        guard state == .playing else {
            if previous != nil { throw intervention("re-duck state=\(state)", progress: previous) }
            return false
        }
        let volume = try await currentVolume()
        // A second interruption inherits our original target only while the slider
        // still matches a write we made. Otherwise the user chose a new baseline.
        let target = previous.flatMap { $0.owns(volume: volume) ? $0.target : nil } ?? .absoluteVolume(volume)
        let progress = MusicControlProgress(target: target, expectedVolume: volume, phase: .attenuating)
        await report(progress)
        var atZero = try await fade(from: volume, to: 0, duration: settings.fadeOutDuration, progress: progress, report: report)
        try Task.checkCancellation()
        try await pause()
        atZero.phase = .paused
        await report(atZero)
        return true
    }

    func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws {
        guard case .absoluteVolume(let original) = progress.target else { throw intervention("invalid restore target", progress: progress) }
        var progress = progress
        if progress.phase == .paused {
            try Task.checkCancellation()
            do {
                try await play()  // The command checks paused state and zero volume at the player.
            } catch MusicControlAdapterError.userIntervened {
                throw MusicControlAdapterError.userIntervened
            } catch {
                // Delivery is uncertain. A retry may restore the slider, but never sends play twice.
                progress.phase = .startingPlayback
                await report(progress)
                throw error
            }
            progress.phase = .startingPlayback
            await report(progress)
        }
        var state = try await playbackState()
        if progress.phase == .startingPlayback {
            state = try await waitForPlayback(from: state)
            if state == .playing {
                progress.phase = .resuming
                await report(progress)
            }
        }
        if state == .paused {
            try await restoreVolumeOnly(progress, report: report)
            return
        }
        guard state == .playing else { throw intervention("restore playback state=\(state)", progress: progress) }
        let actual = try await currentVolume()
        guard progress.owns(volume: actual) else { throw intervention("restore actual=\(actual)", progress: progress) }
        _ = try await fade(from: actual, to: original, duration: settings.fadeInDuration, progress: progress, report: report)
    }

    private func waitForPlayback(from initialState: MusicPlaybackState) async throws -> MusicPlaybackState {
        var state = initialState
        let deadline = ContinuousClock.now + .seconds(1)
        while state != .playing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
            state = try await playbackState()
        }
        if state != .playing || initialState != .playing {
            FlowSoundDiagnostics.log("Player acknowledgement: player=\(playerName) initial=\(initialState) final=\(state)")
        }
        return state
    }

    private func intervention(_ reason: String, progress: MusicControlProgress?) -> MusicControlAdapterError {
        let expected = progress?.expectedVolume.map(String.init) ?? "unknown"
        let attempted = progress?.attemptedVolume.map(String.init) ?? "none"
        let phase = progress.map { String(describing: $0.phase) } ?? "none"
        FlowSoundDiagnostics.log("Player ownership released: player=\(playerName) phase=\(phase) expected=\(expected) attempted=\(attempted) \(reason)")
        return .userIntervened
    }

    func restoreVolumeOnly(_ progress: MusicControlProgress, report: MusicProgressHandler) async throws {
        guard case .absoluteVolume(let original) = progress.target else { return }
        let actual = try await currentVolume()
        guard progress.owns(volume: actual) else { throw intervention("volume-only actual=\(actual)", progress: progress) }
        var progress = progress
        progress.expectedVolume = actual
        if actual != original {
            progress = try await writeStep(original, progress: progress, requiring: nil, report: report)
            _ = try await confirmEndpoint(original, progress: progress, requiring: nil, report: report)
        }
    }

    private func writeStep(_ requested: Int, progress: MusicControlProgress, requiring state: MusicPlaybackState?,
                           report: MusicProgressHandler) async throws -> MusicControlProgress {
        guard let previous = progress.expectedVolume else { throw intervention("step missing baseline", progress: progress) }
        var progress = progress
        progress.attemptedVolume = requested
        await report(progress)
        do {
            try Task.checkCancellation()
            // Do not cancel an already-dispatched volume write between its set and readback.
            // The transport is bounded; the next operation joins this acknowledgement.
            let write = Task { try await writeVolume(requested, ifCurrent: previous, requiringPlayback: state) }
            let actual = try await write.value
            // Only the write acknowledgement may round by one. The next compare remains exact.
            guard abs(actual - requested) <= 1 else {
                throw intervention("step readback=\(actual) request=\(requested)", progress: progress)
            }
            progress.expectedVolume = actual
        } catch MusicControlAdapterError.userIntervened {
            // The compare-and-set rejected the write. Only the previously observed value was ours.
            progress.attemptedVolume = nil
            await report(progress)
            throw MusicControlAdapterError.userIntervened
        }
        // A successful set can land on another integer. Future comparisons use the readback.
        progress.attemptedVolume = nil
        await report(progress)
        return progress
    }

    private func confirmEndpoint(_ target: Int, progress: MusicControlProgress, requiring state: MusicPlaybackState?,
                                 report: MusicProgressHandler) async throws -> MusicControlProgress {
        guard let actual = progress.expectedVolume, actual != target else { return progress }
        // The Music slider may round the native volume after a set. A neighboring
        // setting can map to the desired value; each attempt still compares the exact readback.
        var progress = progress
        var observed = actual
        let adjustment = target - actual
        let adjacent = target + adjustment
        if abs(adjustment) == 1, (0...100).contains(adjacent) {
            progress = try await writeStep(adjacent, progress: progress, requiring: state, report: report)
            observed = progress.expectedVolume ?? actual
        }
        guard observed == target else {
            throw MusicControlAdapterError.volumeMismatch(playerName: playerName, requested: target, observed: observed)
        }
        return progress
    }

    private func fade(from start: Int, to end: Int, duration: TimeInterval, progress: MusicControlProgress,
                      report: MusicProgressHandler) async throws -> MusicControlProgress {
        var progress = progress
        progress.expectedVolume = start
        progress.attemptedVolume = nil
        guard start != end else { return progress }
        let startTime = ContinuousClock.now
        let steps = max(1, Int(duration / FlowSoundConstants.fadeStepDuration))
        var index = 1
        while index <= steps {
            try Task.checkCancellation()
            let previous = progress.expectedVolume ?? start
            let value = start + Int((Double(end - start) * Double(index) / Double(steps)).rounded())
            if value != previous {
                progress = try await writeStep(value, progress: progress, requiring: .playing, report: report)
            }
            if index == steps { break }
            let interval = duration / Double(steps)
            try await ContinuousClock().sleep(until: startTime + .seconds(interval * Double(index)))
            let elapsed = startTime.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            index = min(steps, max(index + 1, Int(seconds / interval) + 1))
        }
        return try await confirmEndpoint(end, progress: progress, requiring: .playing, report: report)
    }
}

struct MusicControlAdapterDescriptor: Sendable, Equatable {
    var id: String
    var displayName: String
    var supportLevel: MusicAdapterSupportLevel
    var bundleIdentifiers: [String]
    var capabilities: MusicAdapterCapabilities
}

enum MusicAdapterSupportLevel: String, Sendable, Equatable {
    case official
    case experimental
    case community
}

struct MusicAdapterCapabilities: Sendable, Equatable {
    var playbackState: MusicPlaybackStateCapability
    var volumeControl: MusicVolumeControlCapability
}

enum MusicPlaybackStateCapability: String, Sendable, Equatable {
    case native
    case menuState
    case audioOutputInference
    case unavailable
}

enum MusicVolumeControlCapability: String, Sendable, Equatable {
    case absolute
    case relativeStep
    case unavailable
}

enum MusicRestoreTarget: Sendable, Equatable {
    case absoluteVolume(Int)
    case playbackOnly
}

enum MusicPlaybackState: Sendable, Equatable {
    case playing
    case paused
    case stopped
    case unknown(String)
}

enum MusicControlAdapterError: LocalizedError {
    case commandFailed(playerName: String, message: String)
    case invalidVolume(playerName: String, output: String)
    case volumeMismatch(playerName: String, requested: Int, observed: Int)
    case unsupportedPlayer(String)
    case userIntervened

    var errorDescription: String? {
        switch self {
        case .commandFailed(let playerName, let message):
            "\(playerName) command failed: \(message)"
        case .volumeMismatch(let player, let requested, let observed):
            FlowSoundLanguage.current == .simplifiedChinese
                ? "\(player) 设定音量后读回 \(observed)%，目标为 \(requested)%。"
                : "\(player) reported volume \(observed)% after setting the target to \(requested)%."
        case .invalidVolume(let playerName, let output):
            "\(playerName) returned an invalid volume: \(output)"
        case .userIntervened:
            "Player state or volume changed; FlowSound stopped controlling it."
        case .unsupportedPlayer(let playerName):
            "\(playerName) is not supported by this adapter."
        }
    }
}

enum MusicControlAdapterFactory {
    static func adapter(for player: ControlledMusicPlayer) -> any MusicControlAdapter {
        switch player {
        case .appleMusic, .spotify:
            AppleScriptMusicControlAdapter(player: player)
        case .neteaseCloudMusic:
            NeteaseCloudMusicControlAdapter()
        }
    }
}

struct AppleScriptMusicControlAdapter: AbsoluteVolumeMusicControlAdapter {
    let player: ControlledMusicPlayer

    private var requiredInstance: Int32?

    init(player: ControlledMusicPlayer = .appleMusic) {
        self.player = player
    }

    func bound(to instance: Int32) -> any MusicControlAdapter {
        var copy = self
        copy.requiredInstance = instance
        return copy
    }

    func instanceIdentifier() async -> Int32? {
        await runningPlayerInstance(expectedPID: requiredInstance)
    }

    var descriptor: MusicControlAdapterDescriptor {
        MusicControlAdapterDescriptor(
            id: player.rawValue,
            displayName: player.displayName,
            supportLevel: .official,
            bundleIdentifiers: player.bundleIdentifiers,
            capabilities: MusicAdapterCapabilities(
                playbackState: .native,
                volumeControl: .absolute
            )
        )
    }

    var playerName: String {
        player.displayName
    }

    func currentVolume() async throws -> Int {
        let output = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            sound volume
        end tell
        """)
        return try parseVolume(output)
    }

    private func parseVolume(_ output: String) throws -> Int {
        guard let volume = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)), (0...100).contains(volume) else {
            throw MusicControlAdapterError.invalidVolume(playerName: playerName, output: output)
        }
        return volume
    }

    func writeVolume(_ volume: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws -> Int {
        let playbackGuard = requiringPlayback == .playing
            ? #"if observedState is not "playing" then return "intervened:state=" & observedState & " volume=" & observedVolume"# : ""
        let output = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            set observedState to (get player state) as string
            set observedVolume to (get sound volume)
            \(playbackGuard)
            if observedVolume is not \(expected) then return "intervened:state=" & observedState & " volume=" & observedVolume
            set sound volume to \(volume)
            set observedVolume to (get sound volume)
            repeat 5 times
                if observedVolume is \(volume) then exit repeat
                delay 0.03
                set observedVolume to (get sound volume)
            end repeat
            return observedVolume
        end tell
        """, operation: "write expected=\(expected) requested=\(volume)")
        return try parseVolume(output)
    }

    func playbackState() async throws -> MusicPlaybackState {
        let output = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "stopped"
        tell application "\(player.appleScriptApplicationName)"
            player state as string
        end tell
        """)
        let state = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch state {
        case "playing":
            return .playing
        case "paused":
            return .paused
        case "stopped":
            return .stopped
        default:
            return .unknown(state)
        }
    }

    func play() async throws {
        _ = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            set observedState to (get player state) as string
            set observedVolume to (get sound volume)
            if observedState is not "paused" or observedVolume is not 0 then return "intervened:state=" & observedState & " volume=" & observedVolume
            play
        end tell
        """, operation: "play expected=paused/0")
    }

    func pause() async throws {
        _ = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            set observedState to (get player state) as string
            set observedVolume to (get sound volume)
            if observedState is not "playing" or observedVolume is not 0 then return "intervened:state=" & observedState & " volume=" & observedVolume
            pause
        end tell
        """, operation: "pause expected=playing/0")
    }

    private func runAppleScript(_ source: String, operation: String = "read") async throws -> String {
        try Task.checkCancellation()
        if let requiredInstance {
            let observed = try await verifiedInstanceIdentifier()
            if observed != requiredInstance {
                FlowSoundDiagnostics.log("Player instance changed: player=\(playerName) operation=\(operation) pid=\(requiredInstance) observed=\(observed.map(String.init) ?? "none")")
                throw MusicControlAdapterError.userIntervened
            }
        }
        let result = try await MusicAutomationScript.run(source)
        if result == "intervened" || result.hasPrefix("intervened:") {
            FlowSoundDiagnostics.log("Player comparison declined: player=\(playerName) pid=\(requiredInstance.map(String.init) ?? "unbound") operation=\(operation) \(result.prefix(100))")
            throw MusicControlAdapterError.userIntervened
        }
        return result
    }

}

struct NeteaseCloudMusicControlAdapter: MusicControlAdapter {
    private let runCommand: @Sendable (NeteaseScriptCommand) async throws -> String

    init(runCommand: @escaping @Sendable (NeteaseScriptCommand) async throws -> String = MusicAutomationScript.runNetease) {
        self.runCommand = runCommand
    }

    var descriptor: MusicControlAdapterDescriptor {
        MusicControlAdapterDescriptor(
            id: ControlledMusicPlayer.neteaseCloudMusic.rawValue,
            displayName: ControlledMusicPlayer.neteaseCloudMusic.displayName,
            supportLevel: .experimental,
            bundleIdentifiers: ControlledMusicPlayer.neteaseCloudMusic.bundleIdentifiers,
            capabilities: MusicAdapterCapabilities(
                playbackState: .menuState,
                volumeControl: .unavailable
            )
        )
    }

    var playerName: String {
        descriptor.displayName
    }

    func playbackState() async throws -> MusicPlaybackState {
        let title = try await runMenuCommand(.playbackState)
        return Self.playbackState(forMenuItemTitle: title)
    }

    func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
        let state = try await playbackState()
        if previous?.phase == .paused {
            return state == .paused
        }
        guard state == .playing else { return false }
        // The Controls menu can toggle playback but cannot report the slider position.
        // Keeping the slider untouched also preserves mute and manual volume changes.
        try await pause()
        await report(MusicControlProgress(target: .playbackOnly, phase: .paused))
        return true
    }

    func restore(_ progress: MusicControlProgress, settings: FlowSoundSettings, report: MusicProgressHandler) async throws {
        guard progress.target == .playbackOnly, progress.phase == .paused,
              try await playbackState() == .paused else { throw MusicControlAdapterError.userIntervened }
        try await play()
        await report(MusicControlProgress(target: .playbackOnly, phase: .resuming))
    }

    static func playbackState(forMenuItemTitle title: String) -> MusicPlaybackState {
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalizedTitle {
        case "pause", "暂停":
            return .playing
        case "play", "播放":
            return .paused
        case "stopped":
            return .stopped
        default:
            return .unknown(title)
        }
    }

    func play() async throws { _ = try await runMenuCommand(.play) }
    func pause() async throws { _ = try await runMenuCommand(.pause) }

    private func runMenuCommand(_ command: NeteaseScriptCommand) async throws -> String {
        do {
            try Task.checkCancellation()
            let result = try await runCommand(command)
            guard result != "intervened" else { throw MusicControlAdapterError.userIntervened }
            // A confirmed menu click belongs to the outgoing operation even if new
            // audio cancels it. Its successor needs the acknowledgement to re-pause.
            if command == .playbackState { try Task.checkCancellation() }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch MusicControlAdapterError.userIntervened {
            throw MusicControlAdapterError.userIntervened
        } catch {
            throw MusicControlAdapterError.commandFailed(
                playerName: playerName, message: Self.accessibilityHintIfNeeded(error.localizedDescription)
            )
        }
    }

    private static func accessibilityHintIfNeeded(_ message: String) -> String {
        guard message.contains("-1719") || message.localizedCaseInsensitiveContains("assistive access") else {
            return message
        }
        return "\(message) FlowSound needs Accessibility permission to control the Netease Controls menu. If FlowSound is already enabled there, remove it and add the current app build again."
    }
}

/// The helper accepts only these fixed commands, never caller-provided AppleScript.
enum NeteaseScriptCommand: String, Sendable {
    case playbackState, play, pause

    var source: String {
        let missing = self == .playbackState ? "stopped" : "intervened"
        let action: String
        if self == .playbackState {
            action = "return name of menu item 1 of controlsMenu"
        } else {
            let expected = self == .play ? ["Play", "播放"] : ["Pause", "暂停"]
            action = """
            set playbackTitle to name of menu item 1 of controlsMenu
            if playbackTitle is not "\(expected[0])" and playbackTitle is not "\(expected[1])" then return "intervened"
            click menu item 1 of controlsMenu
            return "completed"
            """
        }
        return """
        tell application "System Events"
            if not (exists process "NeteaseMusic") then return "\(missing)"
            tell process "NeteaseMusic"
                set controlsMenu to menu 1 of menu bar item 4 of menu bar 1
                \(action)
            end tell
        end tell
        """
    }
}
