# Changelog

All notable changes to Sangeet are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Versions are stamped from `version.env` (`MARKETING_VERSION` / `BUILD_NUMBER`) at build time.

## [Unreleased]

## [0.6.0] - 2026-12-16

### Added

- **Audio Output Device Switcher** — switch Sangeet's per-app audio output (Music & YouTube) to any CoreAudio device (MacBook Speakers, AirPods, Bluetooth headphones, USB DACs, HDMI/DisplayPort, virtual devices) with live hot-plug monitoring and automatic fallback to System Default. Accessible from the Music player bar, Mini Player `⋯`, YouTube Video Settings, Settings → Music → Audio, Playback menu, and `⌘K`.
- **Listen Together ("Jam")** — wire-compatible with `ytm-rs` and Morphe Music rooms (`wss://ytm-rs-jam.grapedjuice.workers.dev`, customizable relay URL). Includes synced host/guest playback, NTP clock sync, `"As Added"` and `"By Listener"` round-robin queue ordering, guest permissions, live sidebar listener badge, Discord Rich Presence invite button, `sangeet.bikram.io/jam/?c=…` invite links, and `sangeet://jam?c=…` deep links.
- **Unified `⌘K` Command Palette across Music & YouTube** — merges the AI Command Bar with live inline search (YouTube Music songs + YouTube videos playable directly from the palette with artwork thumbnails and `+` queue buttons), contextual AI suggestion chips, universal Music/YouTube transport controls, YouTube page navigation, and Audio Output switching.

## [0.5.2] - 2026-12-11

### Fixed

- **Command palette (⌘K) keyboard focus** — a resting mouse cursor no longer steals the
  selection while you use the arrow keys, the list no longer jumps when hovering, and
  focus stays in the search field (Tab and Ctrl-N/P now move the selection).
- **Update check rate limit** — when GitHub's anonymous API limit is reached on a shared
  network, the update check falls back to the releases page instead of failing.

### Changed

- **Redesigned menu-bar Listen panel** with native glass tiles and system controls, and
  no more overlapping artwork glow on matches. It now sizes to its content.

## [0.5.1] - 2026-12-11

### Fixed

- **Random sign-outs after ~20 minutes** — the background session refresh sent
  `.google.com` cookies alongside the `.youtube.com` ones to `accounts.youtube.com`,
  which Google rejected with HTTP 401, and the app treated that as a revoked session.
  The refresh now sends only host-scoped cookies, and a failed refresh no longer signs
  you out (real revocations are still caught by API 401s). Refreshed cookies are saved
  to the Keychain again, so restarts no longer restore a stale session.

### Changed

- Lower memory footprint: hidden main window releases its view tree and caches,
  memory-pressure trimming, leaner audio DSP and API response caching.

## [0.5.0] - 2026-12-10

System-audio recognition, floating lyrics, Discord customization, a first-class
Raycast extension, and a native update checker.

### Added

- **Mac system-audio song recognition** — identify music playing anywhere on your Mac
  (works with headphones) via Core Audio process capture, in addition to microphone input.
- **Menu-bar Song Collector** — collect recognized songs headlessly from the menu bar,
  save-on-detect, and **export collected songs to a YouTube Music playlist**.
- **Customizable Discord Rich Presence** with a live preview card (ytm-rs-style controls
  for fields, artwork, and timestamps).
- **Floating synced-lyrics pill** window that follows the 10 Hz synced-lyrics clock.
- **In-app `⌘K` Quick Command Palette** for playback, navigation, and settings actions.
- **Raycast Extension** (`raycast-extension/`, 11 commands) — inline Search Music and
  Search YouTube UI, headless Identify Song / Identify & Play / Identify Mac Audio,
  Voice Search, Now Playing with quick controls, Play/Pause, Next, Previous, and Like.
- **Raycast Script Commands** gained Identify & Play, Identify Mac Audio, Search Music,
  and Search YouTube entries (`Scripts/raycast/`).
- **Headphone-disconnect auto-pause** — playback pauses when headphones are unplugged
  and output falls back to built-in speakers.
- **Native GitHub Releases update checker** (`UpdaterService`) behind the existing
  Settings → Updates UI; gated until a release feed is configured.
- SponsorBlock segment support in the YouTube video player (Music already had it).
- Recognition `AppIntents` (Identify Song / Identify & Play) for Apple Shortcuts.

### Changed

- Menu-bar recognition surface reworked around the Song Collector (save-on-detect,
  history, export).
- Apple-blue brand accent across the customizer/player chrome.

## [0.4.4] - 2026-12-10

### Fixed

- BCP-47-accurate YouTube audio-track switching (correct language/region matching
  instead of prefix-only guesses).
- Apple-blue brand accent corrections.

## [0.4.3] - 2026-12-10

### Added

- **ShazamKit Tier-1 recognition** when signed with a provisioning profile
  (`Signing/Sangeet.provisionprofile` auto-detected by `Scripts/build-app.sh`).
- Developer ID signing support in the build scripts (`SIGN_IDENTITY`,
  `PROVISIONING_PROFILE` overrides; Veez Developer ID auto-detected).
- Menu-bar mini-player / song-collection surface and Raycast listen shortcuts.

### Changed

- Build script prefers the Apple Development identity matching a development
  provisioning profile's team, falling back to ad-hoc signing.

## [0.4.2] - 2026-12-10

### Added

- **AudD cloud recognition fallback** (Tier 3): WAV upload identification when the
  on-device tiers find no match.
- Microphone automatic gain control (AGC) for recognition and voice search.

## [0.4.1] - 2026-12-10

### Added

- **Pure-Swift `vDSP` acoustic song recognition** (Tier 2) — Shazam-style landmark
  fingerprinting with no third-party code and no provisioning requirement.
- Native **Voice Search** (Apple `Speech`) in both the Music and YouTube surfaces.

## [0.4.0] - 2026-12-10

### Added

- **Native YouTube video player** (`AVPlayer`, adaptive 1080p HLS): captions,
  storyboards, chapters, Shorts, comments, and **Ask Gemini** via `YouTubeAskCore`,
  arbitrated with the music player by `PlaybackArbiter`; `⌘⇧Y` toggles Music ↔ YouTube.
- **Discord Rich Presence** (`DiscordRPCService`).
- **Global Carbon media hotkeys** (`GlobalHotkeysService`).
- Real-time **16-band `vDSP` FFT spectrum** fed from the audio tap.
- Pitch-preserved **0.5×–2.0× playback speed** and **crossfade** between tracks.
- ShazamKit plumbing (completed with provisioning support in 0.4.3).

### Fixed

- `ftypdash` 2× duration bug that prevented `AVQueuePlayer` auto-advancing to the
  next track.

## [0.3.0] - 2026-12-10

### Added

- **Offline Downloads** — save tracks permanently for offline playback
  (`TrackDownloadManager`, Downloads view).
- Bounded **LRU local track cache** (`LocalTrackCache`) for instant zero-network replay.
- **DMG packager** (`Scripts/build-dmg.sh` → `dist/Sangeet-<version>.dmg`, prints SHA-256)
  and **`/Applications` installer** (`Scripts/install.sh`).

### Changed

- Rebranded from *Songeet* to **Sangeet** (app, bundle id `com.sangeet.app`, `sangeet://`
  URL scheme, icon).

## [0.2.0] - 2026-12-10

### Added

- **SponsorBlock** for music playback — privacy-preserving SHA-256 hash-prefix
  segment lookup (`SponsorBlockService`).
- Session **keep-alive** via `accounts.youtube.com/RotateCookies` and `JavaScriptCore`
  solver warm-up so signed-in Premium streams resolve without first-play jank.
- `MixTracklistParser` for Last.fm scrobbling of mixes/radios.
- Stream-quality badge in the player bar.
- **Raycast Script Commands** (`Scripts/raycast/`): Play/Pause, Next, Previous, Like,
  Now Playing, and Identify Song over AppleScript (`.sdef`).

### Changed

- RAM cache budgets tightened across image/API/track caches.
- Loudness Normalization became a first-class setting.
- Custom app icon and branding polish.

### Fixed

- Silent audio in `MTAudioProcessingTap` (unset `numberFramesOut`).
- Swift 6 `MainActor` isolation crashes in `MPMediaItemArtwork` and `AVPlayer` KVO callbacks.
- Now Playing update throttling to stop metadata/update churn.

## [0.1.0] - 2026-12-10

### Added

- Initial pure-native Swift 6 YouTube Music player for macOS, built on the
  [Kaset](https://github.com/sozercan/kaset) SwiftUI foundation (MIT).
- Browser-free InnerTube playback (`StreamResolver`): anonymous `VISIONOS` AAC-LC,
  sticky audio-only HLS fallback, `IOS_PRODUCER` for Made-for-Kids,
  signed-in `WEB_REMIX` with the `JavaScriptCore` EJS challenge solver
  (`JSCChallengeSolver`, bundled Unlicense solver under `Resources/EJS/`).
- `AVQueuePlayer` playback with gapless next-track preloading, in-process
  **6-band biquad EQ + preamp + soft limiter** via `MTAudioProcessingTap`,
  **−14 LUFS loudness normalization**, native AirPlay 2, music-video window,
  and full `MPNowPlayingInfoCenter` / Control Center metadata.
- Keychain-persisted cookies (`CredentialStore` / `CookieArchive`) served from an
  in-memory jar (`NativeCookieStore`) with automatic `Set-Cookie` ingestion;
  ephemeral `.nonPersistent()` login sheet only during Google sign-in.
- Zero third-party SwiftPM dependencies; macOS 15.4+ with Liquid Glass
  enhancements on macOS 26+.
