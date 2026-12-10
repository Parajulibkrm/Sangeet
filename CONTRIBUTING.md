# Contributing to Sangeet

Thanks for helping! Sangeet is a pure-native Swift 6 macOS app — if a change needs a
webview, an npm sidecar, or a third-party Swift package to work, it probably belongs
in a different project. Those two rules are the whole architecture:

1. **Zero persistent WebViews.** No `WKWebView` for playback, browsing, or embeds.
   The single permitted exception is the Google sign-in sheet
   (`LoginWebView`), which uses a `.nonPersistent()` data store, exists only while
   you sign in, and is torn down immediately afterwards.
2. **Zero third-party SwiftPM dependencies.** Apple frameworks only
   (`Package.swift` has `dependencies: []`). The one bundled non-Swift asset is the
   Unlicense EJS challenge solver in `Sources/Sangeet/Resources/EJS/`, run inside
   `JavaScriptCore` and released after 20 s idle.

## Requirements

- macOS 15.4+ (build host and runtime), Liquid Glass features gated to macOS 26+
- Xcode / Swift 6.2+ (`swift-tools-version: 6.2`, Swift language mode `.v6` with
  `StrictConcurrency`)
- Node.js 22+ only if you work on `raycast-extension/`

## Build & test

```bash
swift build                       # debug build
swift test                        # Tests/SangeetTests (Swift Testing)
./Scripts/build-app.sh release    # build/Sangeet.app, stamped from version.env
./Scripts/install.sh              # build + install to /Applications
./Scripts/build-dmg.sh            # release DMG in dist/ (prints SHA-256)
```

CI (`.github/workflows/ci.yml`) runs the same checks — `swift build`, `swift test`,
`plutil -lint Info.plist`, `bash -n` on every shell script, and the Raycast
extension build. Please run `swift test` before opening a PR.

## Where things live

| Area | Path |
|---|---|
| App entry, commands, services wiring | `Sources/Sangeet/KasetApp.swift`, `KasetCommands.swift`, `AppServices.swift` |
| Views | `Sources/Sangeet/Views/` (YouTube surface under `Views/YouTube/`) |
| InnerTube clients & parsers | `Sources/Sangeet/Services/API/` (+ `Parsers/`) |
| Stream resolution | `Services/Streaming/` (`StreamResolver`, `JSCChallengeSolver`, `SponsorBlockService`) |
| Players & DSP | `Services/Player/`, `Services/Audio/` (`MTAudioProcessingTap`, biquads) |
| Auth & cookies | `Services/Auth/` (`CredentialStore`, `NativeCookieStore`, `CookieArchive`) |
| Downloads & cache | `Services/Downloads/` (`TrackDownloadManager`, `LocalTrackCache`) |
| Integrations | `Services/Integrations/` (Discord, hotkeys, recognition, voice search), `Services/Scrobbling/` (Last.fm), `Services/AppIntents/` |
| Ask Gemini core | `Sources/YouTubeAskCore/` (separate target, no UI) |
| Raycast | `raycast-extension/` (TypeScript) and `Scripts/raycast/` (script commands) |
| Tests | `Tests/SangeetTests/` (`StreamResolverTests`, `DownloadsAndCacheTests`, `Stage2Tests`, `VideoPlayerTests`, `AudioDSPAndNowPlayingTests`, `NativeCookieStoreTests`, …) |

## Ground rules

- **Keep the invariants.** No new SPM dependencies, no persistent WebViews, no
  analytics/telemetry. If you think an exception is necessary, open an issue first
  and explain why.
- **Audio effects stay in-process.** EQ/loudness/spectrum go through
  `AudioProcessingTap` — do not add Core Audio process taps or System Audio
  capture for playback features (recognition's Mac Audio mode is the deliberate
  exception, and it is opt-in per use).
- **No secrets in the repo.** Cookies live in the Keychain (`CredentialStore`);
  provisioning profiles are git-ignored. Never commit `.provisionprofile`,
  cookies, API keys, or AudD/Last.fm credentials — tests must use fixtures/mocks.
- **RAM is a feature.** Sangeet's pitch is ~55 MB idle. Avoid unbounded caches;
  bound new caches the way `APICache` / `LocalTrackCache` do, and release
  `JSContext`s and observers promptly.
- **Match the codebase.** Swift 6 strict concurrency (`MainActor` where the
  surrounding code does), existing naming (`*Service`, `*Parser`, `*ViewModel`),
  and the localization pattern (`String(localized:)` + `.lproj` resources).
- **Versioning:** bump `MARKETING_VERSION` / `BUILD_NUMBER` in `version.env` and
  add a `CHANGELOG.md` entry under `[Unreleased]` for user-visible changes.

## Raycast extension

```bash
cd raycast-extension
npm ci            # or npm install
npm run dev       # ray develop — hot-reloads into Raycast
npm run build     # ray build -e dist (what CI runs)
npm run lint
```

Keep `package.json`'s command list (currently 11 commands) in sync with `src/`,
and keep `Scripts/raycast/` script commands working over AppleScript — Sangeet's
`.sdef` (`Sources/Sangeet/Resources/Sangeet.sdef`) is the contract.

## Pull requests

1. Fork, branch from the default branch, keep the diff focused.
2. Run `swift test` (and `npm run build` in `raycast-extension/` if you touched it).
3. Describe what changed and how you verified it; screenshots for UI changes.
4. By contributing you agree your contribution is licensed under the project's
   MIT license (see `LICENSE`, including the Kaset attribution).

## Reporting bugs

Use the bug-report issue template. Include your macOS/Swift versions, steps to
reproduce, and — for audio/recognition issues — the input source (microphone vs
Mac Audio) and whether headphones are connected. **Never paste cookies, tokens,
or provisioning profiles into an issue.**
