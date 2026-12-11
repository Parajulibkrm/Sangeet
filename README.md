<div align="center">

<img src="raycast-extension/assets/icon.png" width="128" alt="Sangeet Icon" />

# Sangeet

**Pure-native Swift 6 YouTube Music & YouTube player for macOS — zero persistent WebViews, zero third-party dependencies, ~80 MB RAM.**

[![macOS 15.4+](https://img.shields.io/static/v1?label=macOS&message=15.4%2B%20Sequoia&style=flat-square&color=blue)](https://www.apple.com/macos/)
[![Liquid Glass macOS 26+](https://img.shields.io/static/v1?label=macOS%2026%2B&message=Liquid%20Glass&style=flat-square&color=7c3aed)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/static/v1?label=Swift&message=6.2&style=flat-square&color=orange)](https://www.swift.org/)
[![Zero SPM Dependencies](https://img.shields.io/static/v1?label=dependencies&message=zero%20SPM&style=flat-square&color=brightgreen)](#architecture)
[![RAM ~80 MB](https://img.shields.io/static/v1?label=RAM&message=~80%20MB&style=flat-square&color=success)](#memory-benchmark)
[![License MIT](https://img.shields.io/static/v1?label=License&message=MIT&style=flat-square&color=lightgrey)](LICENSE)
[![Website sangeet.bikram.io](https://img.shields.io/static/v1?label=website&message=sangeet.bikram.io&style=flat-square&color=0a84ff)](https://sangeet.bikram.io)
[![Version 0.5.1](https://img.shields.io/static/v1?label=version&message=0.5.1&style=flat-square&color=blue)](CHANGELOG.md)

</div>

Sangeet is **one native macOS app for both YouTube Music and YouTube** — a SwiftUI music player
and a full video player in a single process, with no browser, no Electron, and no hidden WebView
subprocesses doing the playback work.

> Not affiliated with YouTube or Google. YouTube and YouTube Music are trademarks of Google LLC.

## Screenshots

<p align="center">
  <img src="docs/screenshots/home.png" width="800" alt="Sangeet YouTube Music home with the now-playing bar" />
</p>

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/youtube.png" alt="Native YouTube video player with comments and related videos" /><br/><sub>YouTube video player</sub></td>
    <td align="center"><img src="docs/screenshots/command-palette.png" alt="⌘K Quick Command Palette" /><br/><sub><code>⌘K</code> command palette</sub></td>
  </tr>
</table>

---

## Why Sangeet?

Most YouTube Music desktop players are a web page in a window: a Chromium/Electron shell or a
persistent `WKWebView` spawns `WebContent` and GPU subprocesses that typically consume
300–600+ MB of RAM just to sit idle, and video/audio controls are whatever the web player exposes.

Sangeet combines [Kaset](https://github.com/sozercan/kaset)'s native SwiftUI macOS experience with
browser-free InnerTube stream resolution (inspired by [ytm-rs](https://github.com/grapedjuice/ytm-rs)):

- **No Chromium, no Electron, no persistent `WKWebView`.** Playback is `AVQueuePlayer` +
  `AVPlayer` fed by resolved streams. The only WebView is a disposable `.nonPersistent()` login
  sheet used during Google sign-in — it is torn down immediately after sign-in and never used
  for playback.
- **Browser-free stream resolution (`StreamResolver`).** Anonymous `VISIONOS` player requests for
  plain AAC-LC (with sticky audio-only HLS fallback), `IOS_PRODUCER` for Made-for-Kids tracks,
  and signed-in `WEB_REMIX` plus an Apple `JavaScriptCore` EJS challenge solver
  (`JSCChallengeSolver`) for Premium 256 kbps and restricted tracks. The JS context is released
  after 20 s idle, so solver memory returns to ~0 MB.
- **In-process audio DSP (`MTAudioProcessingTap`).** EQ, loudness normalization, and limiting run
  inside the player process — no Core Audio process tap, no Screen & System Audio Recording
  permission, no `TCC` prompt for everyday listening.
- **Zero third-party SwiftPM dependencies** (`Package.swift` declares `dependencies: []`). Only
  Apple frameworks, plus the bundled Unlicense JavaScript solver executed in `JavaScriptCore`.

Result: a single-process native app running around **~80 MB RAM**, with native Liquid Glass (macOS 26+), Control Center / Now Playing, AirPlay 2, and system media keys throughout — **~3.5× less memory than `ytm-rs`** and **~9× less than WebView-backed Kaset** (see [Memory benchmark](#memory-benchmark)).

---

## Highlights

### Dual Music + YouTube player

- **Instant source toggle** between YouTube Music and regular YouTube with `⌘⇧Y`.
- Native `AVPlayer` video at adaptive **1080p HLS**, native macOS **Picture-in-Picture**
  (`AVPictureInPictureController`), **Audio-Only** mode, captions/subtitles, storyboards,
  chapters, Shorts, comments, and **Ask Gemini** (`YouTubeAskCore`).

### In-process audio engine

- **6-band biquad EQ** + preamp — in-process, so no System Audio capture permission is needed.
- **Loudness normalization** to a `-14 LUFS` target with a soft limiter.
- Smooth **crossfade**, pitch-preserved **0.5×–2.0× playback speed**.
- Real-time **16-band `vDSP` FFT spectrum**, **AirPlay 2**, and **headphone-disconnect auto-pause**.

### Offline downloads & local track cache

- Save tracks permanently with **Offline Downloads**.
- Bounded **LRU automatic track cache** replays recently played tracks instantly — with zero
  network.

### Song recognition, Song Collector & voice search

- **3-tier recognition:** Apple `ShazamKit` (when signed with a provisioning profile) →
  pure-Swift `vDSP` Shazam discovery → AudD cloud WAV fallback.
- Captures either the **microphone** or **Mac system audio** (works with headphones).
- Headless background identify & auto-play, **Save-on-detect**, a menu-bar **Song Collector**
  with **Export Collected Songs to a YouTube Music playlist**, and Apple `Speech` **Voice Search**
  in both Music and YouTube.

### Integrations & power-user controls

- Customizable **Discord Rich Presence** with a live preview card.
- **Raycast Extension** with **11 commands** (inline Search Music / Search YouTube UI, headless
  Identify, voice search, playback control) plus **Raycast Script Commands** (`Scripts/raycast/`).
- In-app **`⌘K` Quick Command Palette**, **floating synced-lyrics pill**, privacy-preserving
  **SponsorBlock** (Music & YouTube), **global Carbon media hotkeys**, **Apple Shortcuts
  (`AppIntents`)** and AppleScript, **Last.fm scrobbling** (with native `MixTracklistParser`),
  and a native **GitHub Releases update checker**.

---

## Memory benchmark

Measured live on Apple Silicon macOS with Apple's `footprint` tool (`phys_footprint` — the same physical memory metric shown in Activity Monitor) after launching each app and playing a song:

| App | Processes | Memory (`phys_footprint`) | Peak `phys_footprint` | Where the memory goes |
|---|---:|---:|---:|---|
| **Sangeet** | **1** | **~80 MB** | **153 MB** | Native SwiftUI + `AVQueuePlayer` + in-process `MTAudioProcessingTap` — **0 WebKit processes** |
| **ytm-rs** | 1 | **278 MB** *(~3.5×)* | 499 MB | `64 MB` heap + **`179 MB` GPU surfaces** (`104 MB` IOSurface, `43 MB` unmapped graphics, `32 MB` IOAccelerator) — 0 WebKit |
| **Kaset** | 6 | **733 MB** *(~9×)* | 969 MB *(sum)* | `114 MB` main app + **`477 MB` `WebKit.WebContent`** (peak `637 MB`) + `114 MB` `WebKit.GPU` + `22 MB` `WebKit.Networking` + `6 MB` Audio SandboxHelpers (×2) |

> **Why the gap?**
> - **Kaset** keeps a persistent `WKWebView` alive for playback; its three WebKit XPC helpers alone account for **613 MB** (84% of its footprint).
> - **ytm-rs** avoids WebKit, but its custom GPU-rendered UI allocates **~179 MB** of `IOSurface` / `IOAccelerator` textures on macOS.
> - **Sangeet** uses native SwiftUI/AppKit + `AVQueuePlayer` + in-process `MTAudioProcessingTap` in a single process, keeping both CPU heap and GPU surfaces small.

---

## Feature comparison

Sangeet vs. Kaset vs. ytm-rs vs. the YouTube Music web player (browser). ● full · ◐ partial/beta ·
○ no · — not applicable / not documented. Competitor cells reflect public documentation and live
local testing at the time of writing — check upstream for the latest state.

| Dimension | **Sangeet** | Kaset | ytm-rs | YouTube Music (Browser) |
|---|---|---|---|---|
| Platform / Language | macOS · Swift 6 | macOS · Swift | macOS · Rust-based | Web · Chromium |
| Measured RAM | **~80 MB** (1 proc) | 733 MB (6 procs · 613 MB WebKit) | 278 MB (1 proc · 179 MB GPU) | 400–800+ MB |
| Persistent WebView / browser engine | ○ none (disposable login sheet only) | ● persistent `WKWebView` (3 XPC procs) | ○ none | ● entire player is the web page |
| Third-party dependencies | ○ zero SPM deps | ○ Apple frameworks | — | ● browser + web app |
| Native YouTube Music UI | ● SwiftUI | ● SwiftUI | ● desktop UI | ○ website |
| Native regular YouTube video player | ● `AVPlayer`, 1080p HLS | ○ music-focused | ○ music-focused | ● web player |
| Native macOS PiP & audio-only video | ● `AVPictureInPictureController` | ○ | ○ | ◐ browser PiP |
| Offline downloads & local LRU cache | ● both | ◐ downloads | ◐ | ◐ Premium offline in browser |
| In-process EQ (zero TCC prompt) | ● 6-band `MTAudioProcessingTap` | ◐ | ○ | ○ |
| Real-time audio spectrum | ● 16-band `vDSP` FFT | ○ | ○ | ○ |
| Loudness normalization (−14 LUFS) | ● | ◐ | ○ | ○ |
| Playback speed & crossfade | ● 0.5×–2.0× + crossfade | ◐ | ◐ | ◐ speed only |
| Song recognition (mic & Mac system audio) | ● 3-tier, both sources | ○ | ◐ recognition UX | ○ |
| Menu-bar mini-player & Song Collector | ● collector + export to playlist | ◐ mini-player | ○ | ○ |
| Voice search | ● Apple `Speech`, Music & YouTube | ○ | ○ | ◐ browser voice search |
| SponsorBlock (Music & Video) | ● hash-prefix, privacy-preserving | ○ | ○ | ◐ via extension |
| Discord Rich Presence + customizer/preview | ● live preview card | ◐ | ● rich customization (inspiration) | ○ |
| Raycast extension (inline search + controls) | ● 11 commands + script commands | ◐ `kaset-control` reference | ○ | ○ |
| In-app `⌘K` command palette | ● | ○ | ● (inspiration) | ○ |
| Floating synced lyrics | ● pill window | ○ | ○ | ○ |
| Global media hotkeys | ● Carbon hotkeys | ● | ◐ | ◐ browser/OS shortcuts |
| AirPlay 2 & Control Center | ● | ● | ○ | ◐ browser-limited |
| Apple Shortcuts / AppleScript | ● `AppIntents` + `.sdef` | ● | ○ | ○ |
| Headphone-disconnect auto-pause | ● | ○ | ○ | ○ |
| Last.fm scrobbling | ● incl. `MixTracklistParser` | ● | ◐ | ◐ via extension |

---

## Installation & building from source

### Requirements

- **macOS 15.4+** (Sequoia); Liquid Glass enhancements on **macOS 26+**
- **Xcode / Swift 6.2+** (only if building from source)
- Optional: Node.js 22+ for the Raycast extension; a Developer ID / provisioning profile for
  ShazamKit (see below)

### Homebrew (recommended)

This repository doubles as a Homebrew tap via [`Casks/sangeet.rb`](Casks/sangeet.rb):

```bash
brew tap Parajulibkrm/sangeet https://github.com/Parajulibkrm/Sangeet
brew install --cask sangeet
```

Upgrade or completely uninstall later:

```bash
brew upgrade --cask sangeet
brew uninstall --cask --zap sangeet
```

> If a release build is not yet Apple-notarized and macOS Gatekeeper blocks first launch, run
> `xattr -cr /Applications/Sangeet.app` or install with `--no-quarantine`.

### DMG / building from source

Download the latest `Sangeet-<version>.dmg` from [GitHub Releases](https://github.com/Parajulibkrm/Sangeet/releases), or build and install locally:

```bash
# Build and install to /Applications (also clears quarantine for local builds)
./Scripts/install.sh

# Build a distributable DMG -> dist/Sangeet-<version>.dmg and sync Casks/sangeet.rb
./Scripts/build-dmg.sh --update-cask
```

For a plain debug/CI build instead of an app bundle:

```bash
swift build          # debug build
swift test           # unit + integration tests
```

### Raycast

**Extension** (11 commands: inline Search Music / Search YouTube, Identify Song,
Identify & Play, Identify Mac Audio, Voice Search, Now Playing, Play/Pause, Next, Previous,
Like):

```bash
cd raycast-extension && npm install && npm run dev
```

**Script Commands** (no build step): Raycast → Settings → Extensions → Script Commands → **+**
→ select this repo's `Scripts/raycast/` directory. See
[`Scripts/raycast/README.md`](Scripts/raycast/README.md). Sangeet must be installed for the
AppleScript commands to work.

### Signing & ShazamKit (optional)

`Scripts/build-app.sh` auto-detects signing: a profile at `Signing/Sangeet.provisionprofile`
(or the newest `*.provisionprofile` in `Signing/`) and a Developer ID / Apple Development
identity. Overrides: `SIGN_IDENTITY=…` (use `-` for ad-hoc) and `PROVISIONING_PROFILE=…`.
ShazamKit recognition (Tier 1) requires a signed build with a provisioning profile; without
one Sangeet falls back to the pure-Swift `vDSP` tier automatically. Provisioning profiles are
git-ignored (`Signing/*.provisionprofile`) — never commit yours.

### Versioning

`version.env` is the single source of truth (`MARKETING_VERSION=0.5.1`, `BUILD_NUMBER=11`);
`Scripts/build-app.sh` stamps both into the bundle's `Info.plist` at build time.

---

## Architecture

```mermaid
flowchart LR
    UI["Native SwiftUI UI<br/>Music · YouTube · Mini-player<br/>⌘K palette · Lyrics pill"]
    API["InnerTube API clients & parsers<br/>YTMusicClient · YouTubeClient"]
    RES["StreamResolver<br/>VISIONOS / IOS_PRODUCER / WEB_REMIX<br/>+ RotateCookies keep-alive"]
    JSC["JSCChallengeSolver<br/>Apple JavaScriptCore + bundled EJS<br/>(context released after 20 s idle)"]
    PLAYER["AVQueuePlayer / AVPlayer<br/>+ MTAudioProcessingTap DSP<br/>EQ · −14 LUFS · limiter · spectrum"]
    SYS["CoreAudio · AirPlay 2<br/>MPNowPlayingInfoCenter / Control Center"]
    AUTH["CredentialStore (Keychain)<br/>NativeCookieStore in-memory jar"]

    UI --> API
    API --> RES
    RES --> JSC
    RES --> PLAYER
    PLAYER --> SYS
    AUTH -. cookies .-> API
    UI -. sign-in only .-> AUTH
```

**Key invariants** (see [CONTRIBUTING.md](CONTRIBUTING.md)):

1. No persistent `WKWebView` — the login sheet is `.nonPersistent()` and torn down after sign-in.
2. No third-party SwiftPM dependencies — Apple frameworks only.
3. All audio effects run in-process via `MTAudioProcessingTap`; no audio capture permission for
   EQ/loudness.

---

## Attribution & acknowledgments

Generous credit where it is due — Sangeet stands on these projects:

- **[Kaset](https://github.com/sozercan/kaset)** by `sozercan` (MIT) — foundation for the native
  SwiftUI macOS UI, the YouTube Music & YouTube InnerTube API clients/parsers, Last.fm
  scrobbling, the Liquid Glass design language, and the CoreAudio ProcessTap reference.
- **[ytm-rs](https://github.com/grapedjuice/ytm-rs)** by `grapedjuice` (GPL-3.0) — inspiration
  for browser-free InnerTube stream resolution (`VISIONOS` / `IOS_PRODUCER` / `WEB_REMIX`),
  `RotateCookies` keep-alive, rich Discord Rich Presence customization, the command palette,
  and the audio-recognition UX.
- **[yt-dlp / ejs](https://github.com/yt-dlp/ejs)** (Unlicense) — the bundled JavaScript
  `n`/`sig` challenge solver, executed natively inside Apple's `JavaScriptCore`.
- **[SponsorBlock](https://sponsor.ajay.app)** (`ajayyy/SponsorBlock`) — privacy-preserving
  SHA-256 hash-prefix segment-skipping API (only a 2-byte hash prefix of the video ID leaves
  the device).
- **[SongRec](https://github.com/marin-m/SongRec)** (`marin-m/SongRec`, GPL-3.0) — reference for
  the Shazam acoustic-landmark signature format used by the pure-Swift recognition tier.
- **[Pixel-Now-Playing-Universal](https://github.com/YashjitPal/Pixel-Now-Playing-Universal)**
  (`YashjitPal`) — inspiration for the AudD WAV cloud recognition fallback tier.
- **[kaset-control](https://github.com/raycast/extensions/tree/main/extensions/kaset-control)**
  (`endiruslan`) — reference for the Raycast extension workflows.

### Licensing note

Sangeet itself is **MIT** (see [LICENSE](LICENSE), which preserves the Kaset MIT attribution to
`sozercan` alongside Sangeet's). The bundled EJS solver is **Unlicense** (public-domain
dedication), compatible with MIT. ytm-rs and SongRec are **GPL-3.0 inspiration/reference only** —
their code is not vendored or redistributed in this repository — so their terms do not impose
copyleft obligations on Sangeet as distributed; if you reuse those projects' code in your own
fork, you must comply with GPL-3.0 yourself.

---

## Contributing & security

- **Contributing:** see [CONTRIBUTING.md](CONTRIBUTING.md) — Swift 6.2+, macOS 15.4+, the
  zero-dependency / zero-persistent-WebKit rules, and how to run tests.
- **Security:** see [SECURITY.md](SECURITY.md) — Keychain cookie handling, the ephemeral login
  WebView, no telemetry, and how to report a vulnerability.
- **Changelog:** see [CHANGELOG.md](CHANGELOG.md).

## License

MIT — UI & macOS app foundation derived from [Kaset](https://github.com/sozercan/kaset) (MIT,
Copyright © 2025 sozercan). See [LICENSE](LICENSE) for the full text and third-party notices.
