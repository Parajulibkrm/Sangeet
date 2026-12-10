# Security Policy

## Supported versions

Only the latest release in `version.env` (`MARKETING_VERSION`) receives security
fixes. Please reproduce issues on the current version before reporting.

## Reporting a vulnerability

Please report vulnerabilities privately — **do not open a public issue** with
exploit details, and never include real cookies, tokens, or credentials in a report.

1. Use GitHub's **private vulnerability reporting** (repository → Security →
   Advisories → *Report a vulnerability*), if enabled, **or**
2. Contact the maintainers privately via the repository owner profile linked
   from the repo homepage.

Include: affected version/build, macOS version, a minimal reproduction,
impact, and any logs with secrets redacted. We aim to acknowledge within a few
days and to ship a fix before public disclosure where possible.

## How Sangeet handles sensitive data

- **No telemetry, no analytics.** Sangeet contains no crash/analytics SDKs and
  no phone-home beacons. Network traffic is limited to the services you use:
  YouTube/InnerTube, SponsorBlock (hash-prefix lookup), Last.fm (only if you
  connect it), Discord RPC (only if enabled, over the local Discord IPC socket),
  and — only when a recognition tier needs it — the AudD cloud fallback.
- **Cookies live in the Keychain.** Signed-in Google/YouTube cookies are persisted
  via `CredentialStore` / `CookieArchive` in the macOS Keychain — never in
  `UserDefaults`, plist files, or the repo — and served from an in-memory jar
  (`NativeCookieStore`) with automatic `Set-Cookie` ingestion.
- **Ephemeral login WebView.** The only WebView is the Google sign-in sheet. It
  uses a `.nonPersistent()` data store (no on-disk WebKit storage), exists only
  during sign-in, and is torn down immediately after. It is never used for
  playback or browsing.
- **SponsorBlock privacy.** Lookups send only a 4-hex-character (2-byte) SHA-256
  hash prefix of the video ID; the server returns candidate segments and the
  real video ID never leaves the device.
- **Recognition is opt-in per use.** Microphone and Mac system-audio capture run
  only while you actively use Song Recognition / Voice Search / an Identify
  command, under the `NSMicrophoneUsageDescription` /
  `NSAudioCaptureUsageDescription` strings in `Info.plist`. Nothing is recorded
  in the background between sessions.
- **No third-party runtime dependencies.** Zero SwiftPM dependencies means no
  supply-chain surface beyond Apple frameworks and the bundled Unlicense EJS
  solver, which runs in `JavaScriptCore` with its context released after 20 s idle.
- **Updates.** Check `CHANGELOG.md` and the Releases page before installing
  anything from a third-party mirror; verify the DMG SHA-256 printed by
  `Scripts/build-dmg.sh` when building your own release.

## Out of scope

- Issues in third-party services Sangeet talks to (YouTube, Google sign-in,
  SponsorBlock, Last.fm, Discord, AudD) — please report those upstream.
- Vulnerabilities requiring a locally modified/malicious build of Sangeet.
