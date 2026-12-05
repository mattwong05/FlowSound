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
        await MainActor.run {
            descriptor.bundleIdentifiers.lazy.flatMap {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0)
            }.first?.processIdentifier
        }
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
    func writeVolume(_ volume: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws
}

extension AbsoluteVolumeMusicControlAdapter {
    func duck(settings: FlowSoundSettings, previous: MusicControlProgress?, report: MusicProgressHandler) async throws -> Bool {
        var state = try await playbackState()
        if previous?.phase == .startingPlayback, state == .paused {
            state = try await waitForPlayback(from: state)
        }
        if previous?.phase == .paused {
            guard state == .paused, try await currentVolume() == 0 else { throw MusicControlAdapterError.userIntervened }
            return true
        }
        guard state == .playing else {
            if previous != nil { throw MusicControlAdapterError.userIntervened }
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
        guard case .absoluteVolume(let original) = progress.target else { throw MusicControlAdapterError.userIntervened }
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
            try await restoreVolumeOnly(progress)
            return
        }
        guard state == .playing else { throw MusicControlAdapterError.userIntervened }
        let actual = try await currentVolume()
        guard progress.owns(volume: actual) else { throw MusicControlAdapterError.userIntervened }
        _ = try await fade(from: actual, to: original, duration: settings.fadeInDuration, progress: progress, report: report)
    }

    private func waitForPlayback(from initialState: MusicPlaybackState) async throws -> MusicPlaybackState {
        var state = initialState
        let deadline = ContinuousClock.now + .seconds(1)
        while state == .paused, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
            state = try await playbackState()
        }
        return state
    }

    func restoreVolumeOnly(_ progress: MusicControlProgress) async throws {
        guard case .absoluteVolume(let original) = progress.target else { return }
        let actual = try await currentVolume()
        guard progress.owns(volume: actual) else { throw MusicControlAdapterError.userIntervened }
        if actual != original { try await writeVolume(original, ifCurrent: actual, requiringPlayback: nil) }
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
                progress.attemptedVolume = value
                await report(progress)
                try Task.checkCancellation()
                do {
                    try await writeVolume(value, ifCurrent: previous, requiringPlayback: .playing)
                } catch MusicControlAdapterError.userIntervened {
                    // The compare-and-set declined this write; its proposed value is the user's.
                    progress.attemptedVolume = nil
                    await report(progress)
                    throw MusicControlAdapterError.userIntervened
                }
                progress.expectedVolume = value
                progress.attemptedVolume = nil
                await report(progress)
            }
            if index == steps { break }
            let interval = duration / Double(steps)
            try await ContinuousClock().sleep(until: startTime + .seconds(interval * Double(index)))
            let elapsed = startTime.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            index = min(steps, max(index + 1, Int(seconds / interval) + 1))
        }
        return progress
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
    case unsupportedPlayer(String)
    case userIntervened

    var errorDescription: String? {
        switch self {
        case .commandFailed(let playerName, let message):
            "\(playerName) command failed: \(message)"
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
        guard let volume = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw MusicControlAdapterError.invalidVolume(playerName: playerName, output: output)
        }
        return max(0, min(100, volume))
    }

    func writeVolume(_ volume: Int, ifCurrent expected: Int, requiringPlayback: MusicPlaybackState?) async throws {
        let playbackGuard = requiringPlayback == .playing
            ? #"if (player state as string) is not "playing" then return "intervened""# : ""
        _ = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            \(playbackGuard)
            if sound volume is not \(expected) then return "intervened"
            set sound volume to \(max(0, min(100, volume)))
        end tell
        """)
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
            if (player state as string) is not "paused" or sound volume is not 0 then return "intervened"
            play
        end tell
        """)
    }

    func pause() async throws {
        _ = try await runAppleScript("""
        if application "\(player.appleScriptApplicationName)" is not running then return "intervened"
        tell application "\(player.appleScriptApplicationName)"
            if (player state as string) is not "playing" or sound volume is not 0 then return "intervened"
            pause
        end tell
        """)
    }

    private func runAppleScript(_ source: String) async throws -> String {
        try Task.checkCancellation()
        if let requiredInstance, await instanceIdentifier() != requiredInstance {
            throw MusicControlAdapterError.userIntervened
        }
        let result = try await MusicAutomationScript.run(source)
        guard result != "intervened" else { throw MusicControlAdapterError.userIntervened }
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
