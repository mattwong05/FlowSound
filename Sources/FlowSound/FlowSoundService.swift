import Foundation

enum PlayerControlResult: Equatable {
    case unverified
    case succeeded(Date)
    case relinquished
    case failed(String)

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    var diagnosticDescription: String {
        switch self {
        case .unverified: FlowSoundStrings.text(.notVerified)
        case .succeeded(let date):
            FlowSoundStrings.text(.automationSucceeded(DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .medium)))
        case .relinquished: FlowSoundStrings.text(.automationRelinquished)
        case .failed(let message): FlowSoundStrings.text(.diagnosticFailure(message))
        }
    }
}

@MainActor
final class FlowSoundService {
    typealias StateHandler = @MainActor (DuckingState) -> Void
    var onStateChanged: StateHandler?

    private var settings: FlowSoundSettings
    private var musicAdapter: any MusicControlAdapter
    private let activityMonitor: AudioActivityMonitor
    private var stateMachine = DuckingStateMachine()
    private var currentTask: Task<Void, Never>?
    private var cleanupTask: Task<Void, Never>?
    private var cleanupCount = 0
    private var quietTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var generation = UUID()
    private var monitorGeneration = UUID()
    private var quietSince: ContinuousClock.Instant?
    private var quietReason: QuietReason = .signalQuiet
    private var restoreSession: RestoreSession?

    private final class RestoreSession {
        init(player: ControlledMusicPlayer, instance: Int32, adapter: any MusicControlAdapter) {
            self.player = player
            self.instance = instance
            self.adapter = adapter
        }
        let player: ControlledMusicPlayer
        let instance: Int32
        let adapter: any MusicControlAdapter
        var progress: MusicControlProgress?
    }

    private(set) var monitorStatus: AudioMonitorStatus = .stopped {
        didSet { if oldValue != monitorStatus { onStateChanged?(state) } }
    }
    private(set) var restoreDeadline: Date?
    private(set) var lastActivity: AudioActivity?
    private(set) var lastControlResult: PlayerControlResult = .unverified
    private(set) var state: DuckingState = .disabled {
        didSet { onStateChanged?(state) }
    }

    init(settings: FlowSoundSettings, musicAdapter: any MusicControlAdapter, activityMonitor: AudioActivityMonitor) {
        self.settings = settings
        self.musicAdapter = musicAdapter
        self.activityMonitor = activityMonitor
        activityMonitor.onActivityChanged = { [weak self] in self?.handle($0) }
        activityMonitor.onQuietDetected = { [weak self] elapsed in self?.handle(.quiet, elapsedQuiet: elapsed) }
        activityMonitor.onSourceIdleDetected = { [weak self] in self?.handleSourceIdle() }
        activityMonitor.onStatusChanged = { [weak self] in self?.monitorStatusChanged($0) }
    }

    func enable() {
        guard state == .disabled else { return }
        transition(.enable)
        startMonitoring()
    }

    func retry() {
        guard case .error = state else { return }
        cancelControl()
        transition(.enable)
        startMonitoring()
    }

    func disable() {
        guard state != .disabled else { return }
        cancelControl()
        monitorGeneration = UUID()
        monitorTask?.cancel()
        activityMonitor.stop()
        musicAdapter.stopTransientAudio()
        restoreSession?.adapter.stopTransientAudio()
        monitorStatus = .stopped
        lastActivity = nil
        transition(.disable)
        finishWithoutPlaying(detach: false)
    }

    func updateSettings(_ newSettings: FlowSoundSettings, musicAdapter newMusicAdapter: (any MusicControlAdapter)? = nil) {
        let oldSettings = settings
        let playerChanged = newSettings.controlledMusicPlayer != oldSettings.controlledMusicPlayer
        settings = newSettings
        if playerChanged {
            cancelControl()
            finishWithoutPlaying(detach: true)
            lastControlResult = .unverified
            if let newMusicAdapter { musicAdapter = newMusicAdapter }
        }
        guard state != .disabled else { return }
        if playerChanged {
            stateMachine = DuckingStateMachine()
            transition(.enable)
        }
        if newSettings.requiresMonitorRestart(comparedTo: oldSettings) {
            startMonitoring()
        } else if newSettings.quietDuration != oldSettings.quietDuration, quietSince != nil {
            scheduleRestore()
        }
    }

    private func startMonitoring() {
        let token = UUID()
        monitorGeneration = token
        monitorTask?.cancel()
        cancelQuietWindow()
        suspendRestoreForMonitorChange()
        lastActivity = nil
        monitorStatus = .starting
        activityMonitor.stop()
        let monitorSettings = settings
        let cleanup = cleanupTask
        monitorTask = Task { [weak self] in
            await cleanup?.value
            guard let self, !Task.isCancelled, monitorGeneration == token else { return }
            do {
                try await activityMonitor.start(settings: monitorSettings)
                guard !Task.isCancelled, monitorGeneration == token, state != .disabled else { return }
                monitorStatus = .running
                monitorReady()
                // The monitor supplies an initial activity only after observing the new stream.
            } catch {
                guard !Task.isCancelled, monitorGeneration == token, state != .disabled else { return }
                monitorStatusChanged(.failed(error.localizedDescription))
            }
        }
    }

    private func monitorReady() {
        guard state == .starting else { return }
        switch restoreSession?.progress?.phase {
        case .paused: transition(.resumePaused)
        case .attenuating, .startingPlayback, .resuming: transition(.resumePending)
        case nil: transition(.monitorReady)
        }
    }

    private func monitorStatusChanged(_ status: AudioMonitorStatus) {
        guard state != .disabled else { return }
        monitorStatus = status
        switch status {
        case .starting, .recovering, .stopped:
            lastActivity = nil
            cancelQuietWindow()
            suspendRestoreForMonitorChange()
        case .running:
            monitorReady()
        case .failed(let message):
            cancelControl()
            transition(.failed(message))
        }
    }

    private func handle(_ activity: AudioActivity, elapsedQuiet: TimeInterval = 0) {
        guard state != .disabled, monitorStatus == .running else { return }
        lastActivity = activity
        guard cleanupCount == 0 else { return }
        switch activity {
        case .active:
            quietReason = .signalQuiet
            cancelQuietWindow()
            guard state == .listening || state == .restoring || state == .awaitingRecovery else { return }
            transition(.watchedAudioStarted)
            startDucking()
        case .quiet:
            if quietSince == nil {
                quietReason = .signalQuiet
                quietSince = ContinuousClock.now.advanced(by: .seconds(-max(0, elapsedQuiet)))
                FlowSoundDiagnostics.log("quiet reason=signalQuiet (quietDuration=\(String(format: "%.2f", settings.quietDuration))s)")
            }
            guard state == .ducking || state == .pausedByFlowSound || state == .awaitingRecovery else { return }
            scheduleRestore()
        }
    }

    private func handleSourceIdle() {
        guard state != .disabled, monitorStatus == .running else { return }
        lastActivity = .quiet
        guard cleanupCount == 0 else { return }
        quietReason = .sourceIdle
        quietSince = ContinuousClock.now
        guard state == .ducking || state == .pausedByFlowSound || state == .awaitingRecovery else { return }
        if state == .pausedByFlowSound || state == .awaitingRecovery {
            FlowSoundDiagnostics.log("quiet reason=sourceIdle -> fast restore")
            cancelQuietWindow()
            startRestoring()
        } else {
            scheduleRestore()
        }
    }

    private func suspendRestoreForMonitorChange() {
        guard state == .restoring else { return }
        // Cancel before any further play/fade commands. If playback had begun, duck
        // again; if it was still paused, the existing ownership is retained.
        transition(.watchedAudioStarted)
        startDucking()
    }

    private func cancelQuietWindow() {
        quietTask?.cancel()
        quietTask = nil
        quietSince = nil
        restoreDeadline = nil
    }

    private func cancelControl() {
        generation = UUID()
        currentTask?.cancel()
        cancelQuietWindow()
    }

    private func scheduleRestore() {
        guard let quietSince, lastActivity == .quiet, monitorStatus == .running else { return }
        quietTask?.cancel()
        if quietReason == .sourceIdle, state == .pausedByFlowSound || state == .awaitingRecovery {
            FlowSoundDiagnostics.log("quiet reason=sourceIdle -> fast restore")
            cancelQuietWindow()
            startRestoring()
            return
        }
        let deadline = quietReason == .sourceIdle
            ? ContinuousClock.now
            : quietSince.advanced(by: .seconds(settings.quietDuration))
        let remaining = max(0, ContinuousClock.now.duration(to: deadline).secondsValue)
        restoreDeadline = Date().addingTimeInterval(remaining)
        let token = generation
        quietTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard let self, !Task.isCancelled, generation == token,
                  lastActivity == .quiet, monitorStatus == .running else { return }
            // A pending duck owns its completion. It rechecks this same deadline below.
            guard state == .pausedByFlowSound || state == .awaitingRecovery else { return }
            startRestoring()
        }
    }

    private func startDucking() {
        let outgoing = currentTask
        outgoing?.cancel()
        let token = UUID()
        generation = token
        let adapter = musicAdapter
        let player = settings.controlledMusicPlayer
        let operationSettings = settings
        let cleanup = cleanupTask
        currentTask = Task { [weak self] in
            await outgoing?.value
            await cleanup?.value
            guard let self, isCurrent(token) else { return }
            do {
                let owningAdapter = restoreSession.flatMap { $0.player == player ? $0.adapter : nil } ?? adapter
                let instance = try await owningAdapter.verifiedInstanceIdentifier()
                guard isCurrent(token) else { return }
                guard let instance else {
                    restoreSession = nil
                    transition(.duckSkipped)
                    return
                }
                let session: RestoreSession
                if let old = restoreSession, old.player == player, old.instance == instance {
                    session = old
                } else {
                    session = RestoreSession(player: player, instance: instance, adapter: adapter.bound(to: instance))
                    restoreSession = session
                }
                let owned = try await session.adapter.duck(
                    settings: operationSettings,
                    previous: session.progress,
                    isAudioStillActive: { [weak self] in
                        guard let self else { return true }
                        if self.lastActivity == .quiet { return false }
                        return !self.activityMonitor.isAudioCurrentlyQuiet()
                    }
                ) {
                    session.progress = $0
                }
                guard isCurrent(token) else { return }
                guard owned else {
                    restoreSession = nil
                    transition(.duckSkipped)
                    return
                }
                lastControlResult = .succeeded(Date())
                transition(.duckCompleted)
                if lastActivity == .quiet { scheduleRestore() }
            } catch {
                guard isCurrent(token) else { return }
                await controlFailed(error, token: token)
            }
        }
    }

    private func startRestoring() {
        guard let session = restoreSession, let progress = session.progress else { return }
        restoreDeadline = nil
        let token = UUID()
        generation = token
        let operationSettings = settings
        transition(.watchedAudioStopped)
        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let instance = try await session.adapter.verifiedInstanceIdentifier()
                guard isCurrent(token) else { return }
                guard instance == session.instance else {
                    relinquishControl()
                    return
                }
                try await session.adapter.restore(progress, settings: operationSettings) { session.progress = $0 }
                guard isCurrent(token) else { return }
                restoreSession = nil
                lastControlResult = .succeeded(Date())
                transition(.restoreCompleted)
            } catch {
                guard isCurrent(token) else { return }
                await controlFailed(error, token: token)
            }
        }
    }

    var pendingRestoreVolume: Int? {
        guard cleanupCount == 0 else { return nil }
        switch state {
        case .disabled, .error, .pausedByFlowSound, .awaitingRecovery:
            guard case .absoluteVolume(let value) = restoreSession?.progress?.target else { return nil }
            return value
        default: return nil
        }
    }

    func restoreVolumeOnly() {
        guard pendingRestoreVolume != nil else { return }
        cancelControl()
        finishWithoutPlaying(detach: false)
    }

    func shutdown() async {
        if state == .disabled, cleanupCount == 0, restoreSession != nil {
            finishWithoutPlaying(detach: false)
        } else {
            disable()
        }
        await cleanupTask?.value
        await currentTask?.value
    }

    // Always join the outgoing command. Its final write/acknowledgement belongs
    // to this specific session even if the selected player has since changed.
    private func finishWithoutPlaying(detach: Bool) {
        let outgoing = currentTask
        let previousCleanup = cleanupTask
        let session = restoreSession
        if detach { restoreSession = nil }
        guard let session else { return }
        cleanupCount += 1
        cleanupTask = Task { [weak self] in
            await previousCleanup?.value
            await outgoing?.value
            guard let self else { return }
            defer {
                cleanupCount -= 1
                onStateChanged?(state)
            }
            do {
                if let progress = session.progress,
                   let adapter = session.adapter as? any AbsoluteVolumeMusicControlAdapter,
                   (try? await adapter.verifiedInstanceIdentifier()) == session.instance {
                    try await adapter.restoreVolumeOnly(progress) { session.progress = $0 }
                    if restoreSession === session { lastControlResult = .succeeded(Date()) }
                }
                session.progress = nil
                guard restoreSession === session else { return }
                restoreSession = nil
                if case .error = state, monitorStatus == .running {
                    self.retry()
                } else if state == .pausedByFlowSound || state == .awaitingRecovery {
                    transition(.controlRelinquished)
                }
            } catch MusicControlAdapterError.userIntervened {
                session.progress = nil
                guard restoreSession === session else { return }
                relinquishControl()
            } catch {
                FlowSoundDiagnostics.log("Volume restore failed: \(error.localizedDescription)")
                guard restoreSession === session else { return }
                lastControlResult = .failed(error.localizedDescription)
                if state != .disabled { transition(.failed(error.localizedDescription)) }
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool {
        !Task.isCancelled && generation == token && state != .disabled
    }

    private func relinquishControl() {
        FlowSoundDiagnostics.log("Control relinquished for \(musicAdapter.playerName) (state=\(state.label(playerName: musicAdapter.playerName)))")
        restoreSession = nil
        lastControlResult = .relinquished
        if case .error = state, monitorStatus == .running {
            retry()
        } else {
            transition(.controlRelinquished)
        }
    }

    private func controlFailed(_ error: Error, token: UUID) async {
        cancelQuietWindow()
        if case MusicControlAdapterError.userIntervened = error {
            // A playback change transfers playback ownership to the user. Return only
            // a slider we can still identify as ours, even if the player is now paused.
            if let session = restoreSession, let progress = session.progress,
               let adapter = session.adapter as? any AbsoluteVolumeMusicControlAdapter,
               (try? await adapter.verifiedInstanceIdentifier()) == session.instance {
                guard isCurrent(token) else { return }
                do { try await adapter.restoreVolumeOnly(progress) { session.progress = $0 } }
                catch MusicControlAdapterError.userIntervened { /* The user also moved the slider. */ }
                catch {
                    if isCurrent(token) { fail(error) }
                    return
                }
            }
            if isCurrent(token) { relinquishControl() }
        } else {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        lastControlResult = .failed(error.localizedDescription)
        FlowSoundDiagnostics.log("Music control failed: \(error.localizedDescription)")
        transition(.failed(error.localizedDescription))
    }

    private func transition(_ event: DuckingEvent) {
        let oldState = state
        state = stateMachine.send(event)
        if oldState != state {
            FlowSoundDiagnostics.log("state transition: \(oldState.label(playerName: musicAdapter.playerName)) -> \(state.label(playerName: musicAdapter.playerName))")
        }
    }
}

private extension Duration {
    var secondsValue: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

enum FlowSoundConstants {
    static let fadeStepDuration: TimeInterval = 0.1
    static let activeCandidateResetDuration: TimeInterval = 0.75
    static let monitorQuietReleaseDuration: TimeInterval = 1.25
    /// 进入活跃状态后改用更低的保持阈值（施密特触发迟滞），避免视频里的轻声/弱环境音被误判为静音。
    static let activeReleaseThresholdRatio: Double = 0.25
    /// QQ 音乐淡出结束前判断是否跳过 pause->play 的静音探针时长，避免短暂停顿误回弹。
    static let shortAudioQuietProbeDuration: TimeInterval = 0.75
    /// 所有受监听进程停止音频输出后确认空闲的防抖时长（用于语音播完等场景的快恢复）。
    static let sourceIdleConfirmDuration: TimeInterval = 0.4
}
