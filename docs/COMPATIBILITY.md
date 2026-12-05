# Compatibility and release acceptance

This is an evidence record, not a blanket compatibility claim. Minimum deployment target remains macOS 15. Public packages contain Apple Silicon (arm64) and Intel (x86_64) slices. Compiler/SDK version, host OS, runtime OS, app signature and hardware evidence are distinct.

## 0.18.2 real Apple Music playback, 2026-12-05

- Host macOS 27.2.1 (26B131), Apple Silicon, Apple Music 1.7.2. The running app used the all-apps monitor, a 1-second activation delay, 2-second fades and a 3-second quiet window. A separate process played a six-second audio clip. Player state and volume were read independently through Music’s Apple Events interface.
- With 0.18.1, a track playing at 8 reached 0 but never paused or recovered. In a direct command test with Music paused, writes from 0 through 100 at roughly 160 ms intervals returned the requested value except for 1, which returned 0 immediately and again after 40 and 160 ms. The original volume and playback were restored after testing.
- During continuous testing an intermediate build abandoned a fade step because a running Music process briefly disappeared from the application lookup. Across 400 read-only probes both bundle lookup and direct PID lookup missed the same live process three times. Version 0.18.2 rechecks a missing identity for a bounded interval. Tests cover both a returning PID and replacement by another process.
- Five consecutive ordinary cycles on the final ad-hoc 0.18.2 app all reached paused at 0 and returned to playing at 8, as observed through Apple Music. A second clip started during fade-in caused a second confirmed pause and ended at 8 again. All 98 Swift tests and all 30 release safeguard checks passed.
- During a fade-in a separate controller requested 11 while the player was at 3. Once Music acknowledged 11, FlowSound declined its next write and Music still reported 11 after 0.35 and 2.35 seconds. Single competing writes in other runs never produced an observable 11 and the fade continued. Apple Events do not provide an atomic cross-client volume setter. Playback and volume were returned to playing at 8, mute off.
- This establishes behavior on one Apple Music and macOS combination. No previous macOS version was compared in this run.

## 0.18.1 development validation, 2026-12-05

- macOS 27.2.1 (26B131), Apple Silicon, Xcode 27.2 with macOS 27.2 SDK. The local Control Center keyboard and audio logs identify the volume-key feedback source as `com.apple.controlcenter`. The previous build ducked during those events. After that same exclusion was applied to the previous build, fifteen further volume-up events produced no recorded duck. Physical keyboard testing with the new build is still pending.
- All 90 Swift tests and 30 release safeguards passed. The universal 0.18.1 app contains arm64 and x86_64, and its ad-hoc signature passed strict verification. Five Apple Music scripts compiled against the installed Music dictionary.
- Native settings and diagnostic previews passed in English and Simplified Chinese in light and dark mode. The preview verified exact numeric round trips, invalid input rejection, and the waiting-for-samples state with a simulated monitor.
- Volume regressions use the production adapter logic with simulated player commands. Installed-player Automation and Accessibility authorization, external devices, and sleep/wake remain separate hardware checks.
- Browser checks exercised ordered preferences, manual selection across reloads, keyboard dismissal, and desktop/mobile navigation at 375, 782 and 1280 px in light and dark appearances.

## Earlier local evidence — 0.18.0, 2026-09-23

- Host: macOS 26.6.2 on arm64.
- Local toolchain: Xcode 27.0 (27A266a), Swift 6.4, macOS 27.0 SDK. The official download is built separately by GitHub Actions; consult its accompanying `BUILD_INFO.txt` for the published package's actual compiler, SDK and per-architecture metadata.
- Packaging passes the selected SDK explicitly and checks each Mach-O slice's SDK metadata independently from the macOS 15 deployment target. A successful SDK 27 build does not establish macOS 27 runtime behavior.
- All 67 Swift tests passed. Service, settings, signal/PCM, lifecycle fault-injection and command-runner tests use fakes or local non-player commands. They do not open audio devices, grant TCC permissions, or control real players.
- Native UI previews use a fake adapter, a manual monitor and isolated temporary preferences. `scripts/preview-ui.sh` passed rule removal, empty-list Save, exact slider Save, Reset and Cancel in English/Chinese and light/dark appearances, plus overlapping-rule keyboard-focus preservation. All 44 screenshots were reviewed, covering the four Settings panes, empty/long lists, short windows, advanced rules/community adapters, experimental integration, Diagnostics and About. They establish layout/draft behavior only; production preferences are not used for these writes. Native menu behavior and complete keyboard/VoiceOver acceptance still require the installed-app checks below.
- The user reported that 0.17.0 runs on macOS 26. The exact OS build, hardware and tested scenarios were not supplied; this is basic runtime feedback for 0.17.0, not acceptance of 0.18.0 or the complete matrix below.
- All 30 isolated release safeguard checks passed after enabling official ad-hoc distribution, covering configuration, stable release prerequisites, changelog/version checks, per-architecture SDK metadata, preservation of existing artifacts, and aborting on explicitly requested signing or notarization failures. They use mocked compiler/signing/notary commands and do not establish a real Developer ID or notarization result.
- Universal app build, bundle metadata, ad-hoc signature, archive checksum and packaging safeguard checks are software/package evidence only.
- The official 0.18.0 distribution is ad-hoc signed and intentionally not notarized. Its first-launch manual approval path, real-player behavior, energy use and macOS 15/27 runtime behavior remain **not verified in this implementation session**. Developer ID installation is an optional future distribution path, not the current release format.

## Runtime acceptance matrix

Record the exact OS build, machine/architecture, player version, FlowSound version and signature for each run. Mark each case pass/fail/not tested and attach a concise log excerpt. Do not mark all cases passed based on one SDK build.

| Case | macOS 15 | macOS 26 | macOS 27 |
| --- | --- | --- | --- |
| Fresh ad-hoc install and manual first-launch approval | Not tested | Not tested | Not tested |
| Audio capture: grant, deny, revoke, regrant and Retry | Not tested | Not tested | Not tested |
| Apple Music automation and complete fade/pause/restore with existing permission | Not tested | Not tested | See 0.18.2 playback results above |
| Spotify automation and complete fade/pause/restore | Not tested | Not tested | Not tested |
| Netease helper TCC identity, Accessibility and both menu languages | Not tested | Not tested | Not tested |
| Pause ownership: manual play, pause, volume change, quit/restart, switching player | Not tested | Not tested | Not tested |
| Built-in output ↔ AirPods ↔ USB DAC, sample rate change, disconnect | Not tested | Not tested | Not tested |
| Sleep/wake and repeated device recovery with no leaked aggregate devices | Not tested | Not tested | Not tested |
| Safari/WebKit restart, app launch after FlowSound, watched/excluded rules | Not tested | Not tested | Not tested |
| Login item grant/deny and repeated unchanged saves | Not tested | Not tested | Not tested |
| Installed UI: EN/ZH, short screen, keyboard, VoiceOver, light/dark | Not tested | Not tested | Not tested |
| 2-hour idle/playback CPU, wakeups, energy impact and fade latency | Not tested | Not tested | Not tested |

macOS 27 UI regression checks include the native Settings toolbar, sliders and numeric fields, both application-list scroll areas, menu shortcuts, and NSTextView editing/undo. Also check VoiceOver, Increase Contrast and Reduce Transparency on the running app. API availability guards keep the existing macOS 15 path. See [the design rationale](DESIGN.md), Apple's [macOS 27 release notes](https://developer.apple.com/documentation/macos-release-notes/macos-27-release-notes) and [Xcode 27 release notes](https://developer.apple.com/documentation/xcode-release-notes/xcode-27-release-notes).

## Expected failure behavior

- Audio creation failures report a failed monitor, not successful listening. Retry is explicit after a terminal error.
- Device/format/wake changes rebuild only FlowSound's private tap/aggregate, with a finite retry budget. No system output selection or device settings are changed.
- Confirm quiet through measured quiet PCM or successive complete process inventories showing that all monitored sources have stopped. Unknown or failed queries do not authorize playback. Watched-only process-IO activity remains lower-confidence.
- Restore countdown pauses while monitoring is starting/recovering. A fresh observation is required after reconfiguration.
- Observable user edits take priority over a captured volume. Independent user actions and Apple Events cannot be made fully atomic. Netease preserves volume by using only playback commands.
- Deactivate, Quit and changing players cancel playback control. For official players, a bounded cleanup can return the original volume when ownership still matches. Missing permission, changed state or a stopped player may prevent recovery.
- Missing permissions, menu changes, or stopped sample delivery must end in a readable diagnostic rather than an unbounded command or retry loop.

## Release gate

A stable tag must match VERSION and refer to a clean commit contained in origin/main. Stable packaging requires both architectures, valid bundle metadata and signature integrity, the Apple Events entitlement, and checksums. Official releases use ad-hoc signing with manual first-launch approval by default. Developer ID signing and notarization are optional; when selected, credentials, signing, notarization, stapling and Gatekeeper checks must all succeed without an ad-hoc fallback.

Publication status and signing method are separate: an official release can be ad-hoc signed. Automated package checks do not replace the runtime matrix above. Release notes must state the actual distribution method and any unverified runtime scenarios.
