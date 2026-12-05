# FlowSound Website

This is the static landing page for FlowSound.

## Cloudflare Pages

Use these settings:

- Framework preset: `None`
- Build command: leave empty
- Build output directory: `site`
- Production branch: `main`

Recommended custom domain:

```text
flowsound.youseminar.cn
```

The page supports English and Simplified Chinese. It uses the first supported language in the browser’s ordered preferences, with English as the fallback. A saved manual selection takes precedence. The product copy should stay aligned with the app's current support matrix: macOS 15+, official Apple Music and Spotify support, experimental Netease Cloud Music support, and local-first permission handling.

## Release, header and screenshots

The primary action downloads the official [FlowSound 0.18.2 ZIP](https://github.com/mattwong05/FlowSound/releases/download/v0.18.2/FlowSound-0.18.2.zip) in both languages and with JavaScript disabled. The installation guide and release notes link to the same tag. On each release, update these URLs, the static English copy, and both translation dictionaries together. The installation guide covers manual first-launch approval for the ad-hoc signed build. The [compatibility record](../docs/COMPATIBILITY.md) documents the Apple Music playback checks on macOS 27.2.1.

The header stays on one line: the original menu-bar mark plus a text wordmark, navigation links, and a small globe button for language selection. Below 600px, navigation moves into a separate menu. Menus support keyboard focus, Escape, outside-click and keyboard focus dismissal and mutually exclusive opening. Keep the app mark as a CSS mask so it follows the system appearance without padding from the full logo artwork.

The small globe, menu and check icons are unmodified SVGs from [Lucide](https://github.com/lucide-icons/lucide/tree/main/icons), bundled locally under `assets/` with `LUCIDE-LICENSE`. The website needs no icon runtime or CDN.

`assets/settings-{en|zh}-{light|dark}.png` are exact native AppKit captures from `scripts/preview-ui.sh`, with sample rules on macOS 26. Language selection changes both copy and screenshot, and the system color scheme chooses its appearance. Keep the screenshots aligned with the version described on the page. The existing demo video shows the audio-focus workflow; it is not a recording of every current settings screen.

Before deployment, check English and Simplified Chinese in light and dark appearances, at desktop and mobile widths (including the 782px review viewport). Confirm release and installation links, full-size screenshot links, header menu behavior, keyboard focus, and the absence of horizontal overflow. Production `main` tracks the official application release and deploys the static site through Cloudflare Pages.
