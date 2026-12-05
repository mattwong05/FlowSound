# FlowSound

FlowSound is a macOS menu bar app that keeps Apple Music or Spotify playing as background music, then automatically fades and pauses it when other apps start playing audio. When those apps become quiet again, FlowSound resumes the selected music app and fades it back to the previous volume. Netease Cloud Music is available as an experimental adapter.

The target platform is macOS 15+. FlowSound uses Core Audio process taps for outgoing process audio detection. On macOS 26 and newer it can configure taps by bundle identifier; on macOS 15 it tracks process object IDs and rebuilds the tap when relevant processes change.

## Website

The FlowSound landing page is designed for Cloudflare Pages:

```text
flowsound.youseminar.cn
```

The static site lives in [`site/`](site/) and supports English and Simplified Chinese. It follows the first supported language in the browser preferences. A manual choice takes priority on subsequent visits.

## Download

Public releases are published on GitHub:

https://github.com/mattwong05/FlowSound/releases

[Download FlowSound 0.18.0](https://github.com/mattwong05/FlowSound/releases/latest), the current official release, with the redesigned native interface and reliability improvements. It is a universal, ad-hoc signed build, distributed without Developer ID signing or Apple notarization. First launch may require approval in **System Settings > Privacy & Security > Open Anyway**. See [release notes](docs/releases/0.18.0.md) for changes and validation limits.

Download `FlowSound-<version>.zip` and `SHA256SUMS.txt`, then verify the archive:

```sh
shasum -a 256 -c SHA256SUMS.txt
```

See [INSTALL.md](INSTALL.md) for installation, first-run permissions, manual opening instructions, and uninstall steps.

## Branch Policy

The `main` branch tracks the last stable public release. New features and release-candidate fixes are developed on `dev` first, then promoted to `main` only after they are ready for the default download path.

## Trust and Privacy

FlowSound is open source and designed to be local-first:

- No network feature.
- No analytics.
- No ads.
- No audio uploads.
- No saved captured audio.

FlowSound detects whether other apps are producing audio, then controls the selected music app locally through Apple Events or explicit adapter commands. See [PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md) for details.

Apple Music and Spotify support absolute volume, fade, pause and resume. The experimental Netease Cloud Music adapter reads the English or Simplified Chinese Controls menu to pause and resume playback.

Netease requires Accessibility permission for local menu commands. Its volume setting, including mute and changes made during an interruption, stays under the user’s control.

If Netease control still reports `osascript is not allowed assistive access` or `-1719` after enabling Accessibility, remove FlowSound from the Accessibility list and add the current rebuilt app again. macOS can treat a rebuilt ad-hoc signed app as a different automation client.

## Current Implementation

The current build is a native Swift menu bar app with:

- One-click enable and disable from the menu bar.
- A tested ducking state machine.
- Apple Music and Spotify control through AppleScript and `osascript`.
- A `MusicControlAdapter` capability model that separates official absolute-volume players from future experimental or community relative-step adapters.
- Experimental Netease Cloud Music playback control that preserves its volume setting.
- Adapter profile import/export for transparent community adapter metadata. Profiles are local JSON descriptions, not executable plugins, and do not trigger network requests or arbitrary script downloads.
- Fade-out, pause, play, and fade-in behavior.
- Playback-state check so FlowSound only restores music that it paused itself.
- Core Audio process tap monitoring for all non-selected-music-app audio by default.
- Optional watched-app-only monitoring through bundle ID-based taps.
- Automatic Safari expansion to include WebKit audio helper processes used by sites such as YouTube.
- Process-output polling fallback for watched apps when the tap has not produced an RMS activity signal yet.
- Live diagnostics with a restore countdown, permission shortcuts, retry, and an advanced section for manual simulation.
- Split logo assets generated from `FlowSound-iCon.png`, including dark-background, light-background, and menu bar template variants.
- A compact About window with the application icon, version and a short description.
- A localized English and Simplified Chinese interface selected from system language, defaulting to English.
- A native Settings toolbar with General, Applications, Sound, and Tools panes.
- Language selection with System, English, and Simplified Chinese options.
- A Tools panel that lists recently detected audio sources from the last 3 minutes with application name, bundle identifier and watched/excluded status.
- Quick actions in Tools to add recently detected apps to a watched/excluded draft, applied with Save.
- A generated `.icns` app icon bundled into `FlowSound.app`.
- Default activation on launch, with manual Activate / Deactivate control from the menu bar.
- Active and deactivated menu bar icons generated from the supplied icon artwork.
- App bundle packaging with Apple Events and system audio capture usage descriptions.

The default monitoring mode listens to all app audio except the selected music app, FlowSound, common macOS notification services, and known system audio services such as `systemsoundserverd`. You can edit exclusions or switch to watched-app-only mode in Preferences.

## MVP Behavior

- Watch all apps except the selected music app by default, or a configurable whitelist in watched-app-only mode.
- Treat app audio as active only after it produces audio above a threshold for 1 second.
- Fade the selected music app volume down over 2 seconds.
- Pause the selected music app after the fade-out completes.
- Resume the selected music app after 3 seconds of quiet.
- Fade the selected music app volume back to the volume captured before ducking.
- Preserve the captured restore volume if restoring is interrupted by new app audio.
- Skip ducking and restoring when the selected music app is not already playing.
- Provide a one-click menu bar toggle to enable or disable the service.
- Start activated when the app launches.

## Technical Approach

FlowSound is implemented as a native Swift app:

- App shell: AppKit menu bar integration.
- Audio detection: Core Audio process taps through the `AudioActivityMonitor` boundary.
- Signal analysis: short-window RMS or peak detection.
- Music app control: `MusicControlAdapter` implementations. Current official adapters use AppleScript for Apple Music and Spotify with native playback-state and absolute-volume control.
- Coordination: explicit state machine to avoid repeated pause/resume loops.
- Configuration: local settings for selected music app, language, monitoring mode, whitelist, exclusions, thresholds, fade durations, and enablement.

See [ARCHITECTURE.md](ARCHITECTURE.md) and [docs/TECHNICAL_FEASIBILITY.md](docs/TECHNICAL_FEASIBILITY.md) for details.

## Required Environment

For development:

- macOS 15 or newer for the product target.
- Xcode with a recent macOS SDK. The minimum build toolchain is Xcode 26 / Swift 6.2; this development version has also been compiled with Xcode 27 / the macOS 27 SDK.
- Xcode Command Line Tools.
- Swift and Swift Package Manager as provided by Xcode.
- Git, recommended before implementation starts.
- An Apple Developer account is optional. It is only needed to produce Developer ID signed and notarized packages; the official release uses ad-hoc signing and manual first-launch approval.

No third-party runtime dependency is required for the planned MVP.

Optional developer tools:

- SwiftLint for style checks.
- SwiftFormat for consistent formatting.
- Homebrew only if you choose to install optional local tools.

## Required macOS Permissions

FlowSound will need:

- System audio capture permission for Core Audio taps.
- `NSAudioCaptureUsageDescription` in the app Info.plist.
- Apple Events / Automation permission to control Music or Spotify.
- The Apple Events entitlement is included in both ad-hoc and Developer ID signed app bundles. Developer ID packages also enable Hardened Runtime.

If App Sandbox is enabled, Apple Events control of Music and Spotify must be tested carefully because sandboxing changes automation requirements.

Launch at login uses `SMAppService.mainApp`. Preferences only updates the login item when the checkbox value changes. Local `.build/FlowSound.app` builds can report `notFound` before registration or `requiresApproval` after registration; FlowSound treats `notFound` as a state where registration can still be attempted. Release validation should use the actual distributed app bundle installed in `/Applications`, including its first-launch approval and permission prompts.

## Testing

Run automated tests:

```sh
swift test
```

Build a local `.app` bundle:

```sh
scripts/build-app.sh
open .build/FlowSound.app
```

`scripts/build-app.sh` reads `VERSION` and injects it into the generated app bundle `Info.plist`, so the About window and Finder bundle metadata use the same release marker.

Build a release archive and checksum:

```sh
scripts/package-release.sh
ls dist/$(cat VERSION)/test/
```

Release packaging fails if the built bundle version does not match `VERSION` or if `CHANGELOG.md` does not contain a matching release section.

Official releases use ad-hoc signing and manual installation by default. Developer ID signing and notarization are optional distribution choices, not prerequisites for an official version. Stable packaging retains version, tag, branch, architecture, signature-integrity and checksum checks; see [the release process](CONTRIBUTING.md#release-process).

FlowSound is a menu bar app. It does not appear in the Dock and does not open a main window on launch. After opening it, look for the FlowSound glyph in the macOS menu bar.

If the process is running but no menu bar item is visible, check the diagnostics log:

```sh
cat ~/Library/Logs/FlowSound/FlowSound.log
```

On macOS 26, System Settings > Menu Bar > Allow in the Menu Bar is not a reliable way to discover a local development build launched from `.build/FlowSound.app` without login-item registration. The app should still create an `NSStatusItem` while running, but the settings list may not include it.

The menu bar icon uses generated transparent template assets extracted from the wave-and-note glyphs. macOS tints these assets automatically for light and dark menu bars. The activated icon comes from `FlowSound-iCon.png`; the deactivated icon comes from `FlowSound-Deactivate-iCon.png`.

The source `FlowSound-iCon.png` is also split into `Assets/FlowSoundLogoDarkBackground.png` and `Assets/FlowSoundLogoLightBackground.png`; keep the full wordmark for marketing or installer screens. About uses the app icon. The source `FlowSound-Deactivate-iCon.png` is split into `Assets/FlowSoundDeactivateLightBackground.png` and `Assets/FlowSoundDeactivateDarkBackground.png`.

The app icon is checked in as `Assets/FlowSound.icns` and copied into the app bundle during packaging. Finder may cache app icons; if the app icon still looks blank after rebuilding, rename or move the rebuilt `.app`, or relaunch Finder.

## Preferences

Open `Settings…` from the menu bar menu (or press Command-comma while FlowSound is active) to configure:

- General: music app, language, and launch at login.
- Applications: listening mode and separate watched/ignored application lists with names, icons, counts and aligned removal controls. The music player and FlowSound are summarized as always ignored.
- Sound: fade and quiet timing with sliders plus exact numeric inputs, and detection sensitivity.
- Tools: recently detected audio sources, diagnostics window, and diagnostics log path.
- Tools > Community adapters: profile import/export for inspecting and sharing experimental or community adapter metadata.

Adapter profiles describe identity, bundle identifiers, capabilities and permissions. Imported profiles, including previously saved entries, display as community metadata. Executable support and official support levels come from the bundled app. Preferences imports local JSON files from `~/Library/Application Support/FlowSound/AdapterProfiles`.

FlowSound validates bundle identifiers and known Core Audio system process identifiers before saving. Invalid values are ignored and duplicates are removed. Explicitly empty lists stay empty after Save, including deleting the final app. Defaults are used for missing preferences and can be restored with Reset + Save. The selected music app is always excluded from all-apps monitoring. Saving changed monitoring rules or detection parameters restarts the Core Audio process tap when FlowSound is active. Language, fade timing, and unchanged saves do not rebuild the tap.

The Tools tab keeps the raw bundle identifier workflow usable: play audio in another app, refresh Recently Detected Audio Sources, then add the displayed app to the Watched or Excluded draft directly from its row when needed. Click Save to apply the draft. The list keeps sources detected in the last 3 minutes and marks each as watched, excluded, selected music app, or just detected.

Control Center (`com.apple.controlcenter`) and the system sound service (`systemsoundserverd`) are ignored by default, including volume-key feedback on macOS 27. Upgrading adds Control Center to existing nonempty ignore lists unless explicitly watched. Explicitly empty lists and later removals are respected. Apps that play their own notifications can be added individually.

In watched-only mode, Safari expands to its WebKit helpers. Ignoring Safari prevents that expansion. Its dedicated SafariPlatformSupport helper is also excluded. Other apps can use the same WebKit processes, so in all-apps mode you can explicitly ignore a shared helper if you want to exclude it across apps.

The native toolbar and controls follow the system appearance on the running macOS version. See [the design baseline](docs/DESIGN.md) for layout, accessibility and visual acceptance conventions.

## Reliability and Settings

Preferences uses a single draft: application pickers, recent-source actions, raw identifier edits, and Reset only change the draft. Save applies it; Cancel discards it. Applications shows separate watched and ignored columns with app names, icons and fixed removal buttons; bundle identifiers remain under Advanced rules. Exclusions take precedence over watched rules and Safari helper expansion.

Open Diagnostics from the menu or Preferences > Tools to see audio monitoring health, the latest player-control result, Accessibility and login-item status, and the remaining quiet countdown. Opening diagnostics does not request permissions or send playback commands. Automation remains “not yet verified” until a real operation succeeds. The captured stream is a mix; recent output processes are diagnostic hints, not proof of which app triggered a pause.

FlowSound records the original Apple Music or Spotify volume before fading, together with the running player instance and the volume the player reports after a write. Apple Music can round a requested step, especially near mute. A second interruption preserves the original target while FlowSound still owns the fade. Manual volume or playback changes take precedence. Only a pause issued by FlowSound authorizes automatic playback.

If a player command fails, Diagnostics offers Retry. When an original volume is recoverable, the menu also offers to restore just that volume. Deactivating, switching players or quitting attempts to return the old player’s volume without issuing Play. Recovery checks the instance and the observed player state. A player that has quit or lost Automation permission may still require manual adjustment.

No captured audio is written to disk. Logs are local and bounded to a current 1 MiB file plus one rotated file. Hardware and permission checks remain separate from unit tests; see [Compatibility and acceptance](docs/COMPATIBILITY.md).

## Detection Timing

FlowSound does not poll audio volume every 0.1 seconds. Core Audio pushes captured audio buffers into FlowSound through the process tap IO callback. FlowSound computes RMS for those buffers and records the latest audible time.

Core Audio buffers drive the active and quiet decisions. Brief gaps up to 0.75 seconds allow normal variations in a video or song. When callbacks stop, FlowSound polls output processes every 0.5 seconds. Both modes can confirm that all monitored sources have stopped after at least 1.25 seconds of complete, fresh observations. Missing buffers or an unreadable process list alone cannot confirm quiet. Watched-only mode can also use active output IO as a fallback signal.

On macOS 26 and newer, FlowSound configures Core Audio taps by bundle identifier and enables process restoration for apps that restart. On macOS 15, FlowSound configures taps with Core Audio process object IDs and rebuilds the tap when the relevant process list changes. On all supported systems it rebuilds its private tap after output-device/format changes and sleep/wake, with a bounded retry policy. See [the compatibility matrix](docs/COMPATIBILITY.md) for what has actually been validated.

Launch-at-login registration is only attempted when macOS reports FlowSound as not registered. If System Settings already shows a pending approval state, saving Preferences again will not register another login item.

When another app interrupts a fade-in, FlowSound checks the current player volume before ducking again. A user’s new setting takes precedence over a previously captured target.

Useful commands for finding bundle identifiers:

```sh
osascript -e 'id of app "Safari"'
mdls -name kMDItemCFBundleIdentifier -r /Applications/Safari.app
```

Recommended tests for the first implementation:

- Unit tests for the state machine.
- Unit tests for threshold timing and quiet-window timing.
- Unit tests for music app command generation.
- Manual integration tests with Safari media playback in all-apps and watched-app-only modes.
- Manual integration tests with Telegram notification sounds and media playback in all-apps mode.
- Manual permission tests on a fresh macOS user account.

Early testing should prioritize false positives, user manual pause handling, and permission failures.

## References

- Apple Developer: [Capturing system audio with Core Audio taps](https://developer.apple.com/documentation/CoreAudio/capturing-system-audio-with-core-audio-taps)
- Apple Developer: [CATapDescription](https://developer.apple.com/documentation/coreaudio/catapdescription)
- Apple Developer: [NSAudioCaptureUsageDescription](https://developer.apple.com/documentation/bundleresources/information-property-list/nsaudiocaptureusagedescription)
- Apple Developer: [AppleScript commands reference](https://developer.apple.com/library/archive/documentation/AppleScript/Conceptual/AppleScriptLangGuide/reference/ASLR_cmds.html)
