# Songeet

A pure native Swift 6 macOS YouTube Music player that pairs [Kaset](https://github.com/sozercan/kaset)'s native SwiftUI macOS experience with a browser-free InnerTube stream resolution and `AVFoundation` playback engine inspired by [ytm-rs](https://github.com/grapedjuice/ytm-rs).

## Why Songeet?

Instead of hosting a persistent hidden `WKWebView` (which spawns `WebContent` / `GPU` subprocesses consuming 300–600+ MB of RAM) or running an external sidecar binary, Songeet runs **100% natively in Swift** using Apple system frameworks:

- **Zero persistent WebKit**: Cookies are persisted in Keychain (`CredentialStore` / `CookieArchive`) and served from an in-memory jar (`NativeCookieStore`) with automatic `Set-Cookie` ingestion and `accounts.youtube.com/RotateCookies` keep-alive. An ephemeral `.nonPersistent()` `LoginWebView` is only instantiated while signing into Google and torn down immediately afterward.
- **Native InnerTube Stream Resolution (`StreamResolver`)**:
  1. Anonymous `VISIONOS` `/youtubei/v1/player` for plain unciphered AAC-LC (`itag 140` / `139`) with original-track `xtags` selection and loudness metadata.
  2. Automatic sticky `VISIONOS` audio-only HLS (`GROUP-ID="234"`) fallback if googlevideo refuses direct range streams past 1 MiB.
  3. `IOS_PRODUCER` fallback for Made-for-Kids tracks.
  4. Signed-in `WEB_REMIX` + Apple `JavaScriptCore` EJS challenge solver (`JSCChallengeSolver`) for Premium 256 kbps AAC-LC (`itag 141`) and age-restricted / Premium-only tracks — releasing the `JSContext` after 20s idle so idle JS memory returns to 0 MB.
  5. Direct externally-hosted RSS podcast playback, googlevideo second-host failover, and YouTube Music play-history reporting (`PlaybackReporter`).
- **Native `AVQueuePlayer` + In-Process EQ (`NativeMusicPlayer` & `AudioProcessingTap`)**:
  - Hardware-accelerated audio streaming, gapless next-track preloading, native 10 Hz synced-lyrics clock, native AirPlay 2 (`AVRoutePickerView`), native Music Video window (`AVPlayerView`), and full native `MPNowPlayingInfoCenter` / Control Center metadata.
  - 6-band biquad EQ + preamp + loudness normalization (`-14 LUFS` target) + soft limiter via `MTAudioProcessingTap` in-process — no Core Audio process tap and no Screen & System Audio Recording permission required.
- **Zero third-party SwiftPM dependencies**.

## Requirements

- macOS 15.4+ (with Liquid Glass enhancements on macOS 26+)
- Xcode / Swift 6.2+

## Build & Run

```bash
# Run unit and live integration tests
swift test

# Build release Songeet.app bundle
./Scripts/build-app.sh release

# Launch the app
open build/Songeet.app
```

## License

MIT — UI & macOS app foundation derived from [Kaset](https://github.com/sozercan/kaset) (MIT).
