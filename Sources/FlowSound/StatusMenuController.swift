import AppKit

@MainActor
final class StatusMenuController {
    private let service: FlowSoundService
    private let activityMonitor: SimulatableAudioActivityMonitor
    private let settingsStore: FlowSoundSettingsStore
    private let statusItem = NSStatusBar.system.statusItem(withLength: 28)
    private let menu = NSMenu()
    private let aboutWindowController = AboutWindowController()
    private lazy var diagnosticsWindowController = StartupWindowController(service: service, activityMonitor: activityMonitor, settingsStore: settingsStore)
    private lazy var preferencesWindowController = PreferencesWindowController(settingsStore: settingsStore, diagnostics: diagnosticsWindowController)
    private let statusMenuItem = NSMenuItem(title: FlowSoundStrings.text(.status(FlowSoundStrings.text(.deactivated))), action: nil, keyEquivalent: "")
    private let restoreVolumeItem = NSMenuItem(title: "", action: #selector(restoreVolumeOnly), keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: FlowSoundStrings.text(.menuActivate), action: #selector(toggleEnabled), keyEquivalent: "")
    private let diagnosticsMenuItem = NSMenuItem(title: FlowSoundStrings.text(.menuShowDiagnostics), action: #selector(showDiagnostics), keyEquivalent: "")
    private let preferencesMenuItem = NSMenuItem(title: FlowSoundStrings.text(.menuPreferences), action: #selector(showPreferences), keyEquivalent: ",")
    private let aboutMenuItem = NSMenuItem(title: FlowSoundStrings.text(.menuAbout), action: #selector(showAbout), keyEquivalent: "")

    init(
        service: FlowSoundService,
        activityMonitor: SimulatableAudioActivityMonitor,
        settingsStore: FlowSoundSettingsStore
    ) {
        self.service = service
        self.activityMonitor = activityMonitor
        self.settingsStore = settingsStore
    }

    func install() {
        FlowSoundDiagnostics.log("installing status menu")
        configureStatusButton()
        configureMenu()

        service.onStateChanged = { [weak self] state in
            self?.render(state)
        }
        render(service.state)
        applySettings(settingsStore.settings)
    }

    func applySettings(_ settings: FlowSoundSettings) {
        guard let button = statusItem.button else { return }
        button.title = ""
        button.imagePosition = .imageOnly
        statusItem.length = 28
        FlowSoundDiagnostics.log("menu bar text visibility: false")
        refreshMenuTitles()
        render(service.state)
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else {
            FlowSoundDiagnostics.log("statusItem.button is nil")
            return
        }

        button.title = ""
        button.imagePosition = .imageOnly
        button.toolTip = "FlowSound"

        updateStatusIcon(for: service.state)
    }

    private func configureMenu() {
        toggleMenuItem.target = self
        diagnosticsMenuItem.target = self
        preferencesMenuItem.target = self
        aboutMenuItem.target = self

        restoreVolumeItem.target = self
        menu.addItem(statusMenuItem)
        menu.addItem(restoreVolumeItem)
        menu.addItem(.separator())
        menu.addItem(toggleMenuItem)
        menu.addItem(.separator())
        menu.addItem(preferencesMenuItem)
        menu.addItem(diagnosticsMenuItem)
        menu.addItem(aboutMenuItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: FlowSoundStrings.text(.menuQuit), action: #selector(quit), keyEquivalent: "q"))
        menu.items.last?.target = self
        statusItem.menu = menu
        FlowSoundDiagnostics.log("status menu configured with \(menu.items.count) items")
    }

    private func render(_ state: DuckingState) {
        let label: String
        switch service.monitorStatus {
        case .starting:
            label = FlowSoundStrings.text(.monitorStarting)
        case .recovering:
            label = FlowSoundStrings.text(.monitorRecovering)
        case .failed(let message):
            label = FlowSoundStrings.text(.diagnosticFailure(message))
        case .running, .stopped:
            label = state.label(playerName: settingsStore.settings.controlledMusicPlayer.displayName)
        }
        FlowSoundDiagnostics.log("render state: \(label)")
        // Keep errors in the diagnostics window from making the menu excessively wide.
        let menuLabel = label.count > 72 ? String(label.prefix(71)) + "…" : label
        statusMenuItem.title = menuLabel
        statusMenuItem.toolTip = label
        if let volume = service.pendingRestoreVolume {
            restoreVolumeItem.title = FlowSoundStrings.text(.restoreVolumeOnly(settingsStore.settings.controlledMusicPlayer.displayName, volume))
            restoreVolumeItem.isHidden = false
        } else {
            restoreVolumeItem.isHidden = true
        }
        toggleMenuItem.title = state == .disabled ? FlowSoundStrings.text(.menuActivate) : FlowSoundStrings.text(.menuDeactivate)

        if let button = statusItem.button {
            button.toolTip = "FlowSound: \(label)"
            button.setAccessibilityLabel("FlowSound")
            button.setAccessibilityValue(label)
        }
        updateStatusIcon(for: state)
    }

    private func refreshMenuTitles() {
        preferencesMenuItem.title = FlowSoundStrings.text(.menuPreferences)
        aboutMenuItem.title = FlowSoundStrings.text(.menuAbout)
        diagnosticsMenuItem.title = FlowSoundStrings.text(.menuShowDiagnostics)
        menu.items.last?.title = FlowSoundStrings.text(.menuQuit)
    }

    @objc private func restoreVolumeOnly() { service.restoreVolumeOnly() }

    @objc private func toggleEnabled() {
        if service.state == .disabled {
            service.enable()
        } else {
            service.disable()
        }
    }

    @objc private func showAbout() {
        aboutWindowController.show()
    }

    @objc func showPreferences() {
        preferencesWindowController.show()
    }

    @objc func showDiagnostics() {
        diagnosticsWindowController.show()
    }

    func copyDiagnosticsPath() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(FlowSoundDiagnostics.logPath, forType: .string)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func loadBundledImage(named name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    private var lastStatusIconName: String?

    private func updateStatusIcon(for state: DuckingState) {
        let resourceName = state == .disabled ? "FlowSoundMenuBarInactiveTemplate" : "FlowSoundMenuBarActiveTemplate"
        guard resourceName != lastStatusIconName, let button = statusItem.button else { return }

        if let image = NSImage(named: resourceName) ?? loadBundledImage(named: resourceName) {
            image.isTemplate = true
            image.size = NSSize(width: 22, height: 16)
            button.image = image
            lastStatusIconName = resourceName
        } else if let legacyImage = NSImage(named: "FlowSoundMenuBarTemplate") ?? loadBundledImage(named: "FlowSoundMenuBarTemplate") {
            legacyImage.isTemplate = true
            legacyImage.size = NSSize(width: 22, height: 16)
            button.image = legacyImage
            lastStatusIconName = "FlowSoundMenuBarTemplate"
        } else if let image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "FlowSound") {
            image.isTemplate = true
            button.image = image
            lastStatusIconName = "music.note"
        } else {
            lastStatusIconName = "text-only"
            FlowSoundDiagnostics.log("using text-only status item")
        }
    }
}
