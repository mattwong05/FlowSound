# Architecture

## Product Shape

FlowSound is a native macOS menu bar app. It runs quietly in the background, exposes a compact status menu, and keeps automation reversible.

## Components

### MenuBarApp

Owns the app lifecycle and user-facing status.

Responsibilities:

- Start and stop the service.
- Show current state and permission errors.
- Open settings.
- Trigger manual recovery actions if Music control fails.
- Open diagnostics manually from the menu bar menu.
- Start the service activated by default on launch.
- Swap the menu bar icon when the service is activated or deactivated.

### Diagnostics

Writes local startup and status item events to `~/Library/Logs/FlowSound/FlowSound.log`.

The log is serialized on a utility queue, rotates at 1 MiB, retains one previous file, and is local-only. It exists because macOS menu bar apps can otherwise fail invisibly: no Dock icon, no main window, and no terminal output when launched through Finder.

### AudioWatcher

Owns audio activity detection. The current implementation uses `CoreAudioProcessTapMonitor` for bundle ID-based process taps and keeps manual simulation methods for debugging.

Responsibilities:

- Create and destroy Core Audio process taps.
- Recreate taps when the watched app whitelist changes.
- Support all-apps monitoring by excluding the selected music app and FlowSound from an exclusive process tap.
- Wrap the tap in a private aggregate device and start an IO proc.
- Read captured audio buffers.
- Compute RMS level from the captured PCM buffers.
- Poll matching Core Audio process objects for active output IO as a fallback signal.
- Emit observed active/quiet events separately from stopped/starting/running/recovering/failed status. Startup is async/throwing; errors reach the service.

### SignalDetector

Converts raw audio buffers into stable activity decisions.

Responsibilities:

- Compute RMS or peak level.
- Apply threshold and minimum active duration.
- Keep the active candidate through short low-RMS gaps.
- Apply quiet duration before restore.
- Use a short timer to release active state after recent audible buffers stop.
- Confirm idle output from successive complete process inventories when PCM stops. Use output IO as an activity fallback only in watched-only mode.
- Avoid sending duplicate state changes.

### MusicControlAdapter

Controls music apps through a narrow automation adapter boundary. The current official implementations use `osascript` to run short AppleScript commands for Apple Music and Spotify.

Responsibilities:

- Declare adapter identity, support level, bundle identifiers, playback-state capability, and volume-control capability.
- Read and store the selected music app volume before FlowSound changes it when the adapter supports absolute volume.
- Read the selected music app playback state before ducking through the adapter's declared strategy.
- Fade volume down and up through an adapter-appropriate control model.
- Pause and play the selected music app.
- Report automation failures without hiding them.

`AbsoluteVolumeMusicControlAdapter` is the stable path used by Apple Music and Spotify. It exposes native playback-state reads plus `0...100` volume reads and writes. Future experimental or community adapters can declare other capabilities, such as menu-derived playback state or relative-step volume control, without pretending that every player exposes a reliable absolute volume.

The experimental Netease Cloud Music adapter reads the Controls menu in English or Simplified Chinese and issues playback commands only. Its menu exposes no reliable absolute volume. Muted playback, a quiet recording and a manually selected low volume all retain the original slider setting.

Adapter profiles are local JSON metadata that describe support level, bundle identifiers, capabilities, permissions, and notes. FlowSound can import and export profiles for review and sharing, but imported profiles are not executed as arbitrary scripts, do not download scripts, and do not require network access. This metadata-only format is intentionally not enough to add a brand-new controllable music app by itself; executable adapter behavior must still be implemented inside the trusted `MusicControlAdapter` boundary.

### DuckingStateMachine

Coordinates the product behavior.

Initial states:

- `disabled`
- `starting`
- `listening`
- `ducking`
- `pausedByFlowSound`
- `restoring`
- `error`

Important rules:

- Resume only when FlowSound paused the selected music app.
- Skip ducking when the selected music app is paused or stopped before watched audio starts.
- Cancel restore if watched audio becomes active again.
- Cancel fade-in or fade-out when service is disabled.
- Never overwrite the user's captured restore volume during interrupted duck/restore cycles.

### SettingsStore

Persists local configuration.

Initial settings:

- Selected music app.
- Language preference.
- Enabled flag.
- Audio monitoring mode.
- Excluded bundle identifiers for all-apps monitoring mode.
- User-editable whitelisted bundle identifiers.
- Active threshold.
- Active duration.
- Quiet duration.
- Fade-out duration.
- Fade-in duration.
- Recent audio source history for diagnostics and bundle identifier discovery.

Settings are stored in `UserDefaults` through `FlowSoundSettingsStore`. Updates are applied to the menu bar presentation immediately and forwarded to `FlowSoundService`.

Audio monitoring mode is persisted in `UserDefaults`. The default mode monitors all app audio except the selected music app, FlowSound, and common macOS notification services. Watched-app-only mode uses the user-editable bundle identifier list.

Watched bundle identifiers are parsed from Preferences, validated, deduplicated, and persisted. Missing preferences use registered defaults. Explicitly empty lists remain empty across saves/restarts; invalid entries are filtered. The selected music player and FlowSound stay implicitly excluded.

In watched mode, apply parent exclusions before expanding Safari to WebKit helpers. An ignored Safari also excludes its dedicated helper. Shared WebKit helper identifiers may be watched or excluded explicitly.

Preferences uses a non-customizable native `NSToolbar` with General, Applications, Sound and Tools panes. General owns music/language/login options. Sound owns sliders and precise timing fields. Applications uses two `ApplicationRuleColumn` views with fixed headers and independent scrolling, while the selected music player and FlowSound are summarized as always ignored. The advanced editor retains the complete identifier lists. Tools owns recent audio sources and diagnostics, with community profile tools collapsed initially. All editable controls, application pickers and recent-source actions update one draft; Save persists it and Cancel discards it. Native semantic colors and controls follow the host system appearance; visual conventions live in `docs/DESIGN.md`.

### LoginItemController

Controls launch-at-login using `SMAppService.mainApp`.

Responsibilities:

- Read the current login item status.
- Register FlowSound from `notRegistered` or `notFound` states.
- Unregister FlowSound from `enabled` or `requiresApproval` states.
- Avoid repeated registration while macOS is waiting for login item approval.
- Avoid touching the login item when Preferences is saved without changing the checkbox.
- Open System Settings > Login Items when user approval is needed.

Local debug builds may report `notFound` before registration. FlowSound attempts registration instead of treating that status as an app-level unavailable state, but release validation should still use a signed and installed app.

### LogoAssets

Generated by `scripts/generate-logo-assets.swift` from `FlowSound-iCon.png` and `FlowSound-Deactivate-iCon.png`.

Outputs:

- `Assets/FlowSoundLogoDarkBackground.png`
- `Assets/FlowSoundLogoLightBackground.png`
- `Assets/FlowSoundMenuBarTemplate.png`
- `Assets/FlowSoundMenuBarActiveTemplate.png`
- `Assets/FlowSoundMenuBarInactiveTemplate.png`
- `Assets/FlowSoundDeactivateLightBackground.png`
- `Assets/FlowSoundDeactivateDarkBackground.png`
- `Assets/FlowSound.icns`

The menu bar icon uses transparent template assets so macOS can tint them for light and dark menu bars.

The app bundle icon uses the generated `.icns` file declared through `CFBundleIconFile`.

### Release Packaging

`scripts/package-release.sh` builds and signs the universal app bundle, packages the ZIP archive, and writes a SHA-256 checksum. Official releases use ad-hoc signing and manual first-launch approval by default.

Release packaging responsibilities:

- Use `scripts/build-app.sh release` as the app bundle source.
- Treat `VERSION` as the source of truth for app bundle version metadata.
- Inject `VERSION` into the generated `Info.plist` before signing or archiving.
- Fail release packaging if bundle metadata or changelog release notes do not match `VERSION`.
- Allow developers to build and verify ad-hoc test archives locally.
- Verify the Apple Events entitlement and signature for stable releases. When Developer ID distribution is selected, require its signing and notarization checks to pass. Manual workflow runs produce test artifacts.
- Stage complete artifacts before renaming into `dist/<version>/<test|stable>/`; refuse existing output. Include the zip, checksums, release notes and build provenance.
- Keep release notes explicit about macOS 15+, supported music apps, and required permissions.

### Website

The public landing page lives in `site/` as a static Cloudflare Pages site.

Responsibilities:

- Present FlowSound clearly without marketing-heavy copy.
- Embed the YouTube demo video.
- Link to GitHub Releases and source code.
- Explain audio capture, Automation, and Login Item permissions in direct language.
- Support English and Simplified Chinese with browser-language detection and manual switching.
- Support light and dark mode through `prefers-color-scheme`.

## Default Configuration

- Default selected music app: Apple Music.
- Monitoring mode: all apps except the selected music app.
- Default exclusions include the selected music app, FlowSound, notification services, Control Center and `systemsoundserverd`.
- Initial watched-app-only whitelist: Safari and Telegram.
- Active duration: 1 second.
- Quiet duration: 3 seconds.
- Fade-out duration: 2 seconds.
- Fade-in duration: 2 seconds.

## Data Flow

```mermaid
flowchart LR
    Apps["Other app audio"] --> AudioWatcher["AudioWatcher"]
    AudioWatcher --> SignalDetector["SignalDetector"]
    SignalDetector --> StateMachine["DuckingStateMachine"]
    StateMachine --> MusicControlAdapter["MusicControlAdapter"]
    Menu["Menu bar toggle"] --> StateMachine
    Settings["SettingsStore"] --> AudioWatcher
    Settings --> SignalDetector
    Settings --> MusicControlAdapter
    Settings --> LoginItem["LoginItemController"]
```

## Design Decisions

- Use Core Audio process taps instead of microphone input so FlowSound detects app output, not room sound. The codebase currently keeps this behind `AudioActivityMonitor`.
- Use all-apps-except-selected-music-app monitoring by default to avoid per-app bundle identifier friction.
- Use an excluded identifier list to filter the selected music app, FlowSound, common notification services, known system audio services, and user-selected Safari helpers from monitoring.
- Use process-output polling as a lower-confidence fallback in watched mode only when fresh PCM is unavailable; real silent PCM takes precedence.
- Record recent Core Audio output processes for Preferences > Tools so users can discover real bundle identifiers without guessing.
- Use AppleScript as a small official adapter implementation instead of ScriptingBridge-heavy integration.
- Keep adapter capability metadata explicit so unreliable player integrations can be labeled experimental or community-supported instead of being presented as native support.
- Use Core Audio bundle-ID tap configuration on macOS 26 and newer. On macOS 15, use Core Audio process object IDs and observe relevant process-list changes because `CATapDescription.bundleIDs` and process restoration are macOS 26+ API.
- Keep the first version local-only with no network service.
- Treat permission failures as first-class app states.

## Control ownership and recovery

`FlowSoundService` associates a restore session with the player and its running instance. For absolute-volume players it records the original volume, the volume changed by FlowSound and the phase of playback control. Retry reconciles that information with the player. A manual change takes precedence. Monotonic quiet deadlines and monitor generations keep observations from earlier monitoring sessions out of later decisions.

The audio layer owns listeners for default output, device liveness/rate, tap format, sleep/wake and macOS 15 process changes. Recovery uses debouncing and bounded attempts. Missing samples are not evidence of silence. PCM format validation and activity timing live in pure helpers; lifecycle fault tests inject startup/cleanup functions without opening devices.

`BoundedProcessRunner` serializes bounded player commands. Each official-player fade step checks playback and the last observed volume before writing. Its acknowledgement includes the player’s actual volume, since the device can quantize a requested value. The Netease helper runs a fixed playback command on the main thread of a short-lived child of the signed app. Imported profiles are community metadata. Signed installation tests cover the helper’s permission identity.

Diagnostics reads service health, recent automation outcomes, permission hints, and a countdown. It does not claim exact source attribution from a mixed stream. Opening diagnostics is read-only; simulation and retry require explicit button actions. Deactivation cancels commands and relinquishes ownership without automatically playing the old player.
