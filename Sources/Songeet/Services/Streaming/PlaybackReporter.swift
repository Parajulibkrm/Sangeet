import Foundation

/// Tells YouTube the account played a song, so it lands in watch history, the way
/// music.youtube.com does: one ping to `videostatsPlaybackUrl` when playback
/// starts, then periodic `videostatsWatchtimeUrl` pings while it plays.
/// Silently no-ops when signed out or when the response carried no tracking URLs.
actor PlaybackReporter {
    static let shared = PlaybackReporter()

    private struct SessionState {
        var cpn: String
        var tracking: PlaybackTrackingURLs
        var durationSeconds: TimeInterval?
        var authProvider: (@Sendable () async -> StreamAuthContext?)?
        var startedAt: Date
        var lastReportedPosition: TimeInterval = 0
        var lastPosition: TimeInterval = 0
        var lastReportAt: Date?
        var lastIsPlaying: Bool = true
    }

    private static let origin = "https://music.youtube.com"
    private static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
    private static let throttle: TimeInterval = 30

    private let session: URLSession
    private var sessions: [String: SessionState] = [:]

    init() {
        self.session = URLSession(configuration: APISessionConfiguration.make())
    }

    // MARK: - Public API

    /// Pings `videostatsPlaybackUrl` once playback starts and begins watchtime
    /// reporting for `videoId`. No-op unless signed in with tracking URLs.
    func reportPlaybackStart(
        videoId: String,
        tracking: PlaybackTrackingURLs?,
        durationSeconds: TimeInterval? = nil,
        authProvider: (@Sendable () async -> StreamAuthContext?)? = nil
    ) async {
        guard let tracking, tracking.playbackURL != nil else { return }
        guard let auth = await self.resolveAuth(authProvider) else { return }

        let cpn = Self.makeCPN()
        self.sessions[videoId] = SessionState(
            cpn: cpn,
            tracking: tracking,
            durationSeconds: durationSeconds,
            authProvider: authProvider,
            startedAt: Date()
        )
        var items = [URLQueryItem(name: "ver", value: "2"),
                     URLQueryItem(name: "c", value: "WEB_REMIX"),
                     URLQueryItem(name: "cpn", value: cpn),
                     URLQueryItem(name: "el", value: "detailpage")]
        if let durationSeconds {
            items.append(URLQueryItem(name: "len", value: Self.seconds(durationSeconds)))
        }
        if let url = Self.appending(items, to: tracking.playbackURL!) {
            _ = await self.ping(url, auth: auth)
        }
        DiagnosticsLogger.player.info("reported playback start for \(videoId, privacy: .public)")
    }

    func reportPlaybackStart(
        stream: ResolvedStream,
        authProvider: (@Sendable () async -> StreamAuthContext?)? = nil
    ) async {
        await self.reportPlaybackStart(
            videoId: stream.videoId,
            tracking: stream.tracking,
            durationSeconds: stream.durationSeconds,
            authProvider: authProvider
        )
    }

    func reportPlaybackStart(
        videoId: String,
        tracking: PlaybackTrackingURLs?,
        duration: TimeInterval,
        authProvider: @escaping @Sendable () async -> StreamAuthContext?
    ) async {
        await self.reportPlaybackStart(
            videoId: videoId,
            tracking: tracking,
            durationSeconds: duration > 0 ? duration : nil,
            authProvider: authProvider
        )
    }

    func reportWatchtime(
        videoId: String,
        currentTime: TimeInterval,
        duration: TimeInterval,
        isPlaying: Bool,
        authProvider: @escaping @Sendable () async -> StreamAuthContext?
    ) async {
        await self.reportWatchtime(
            videoId: videoId,
            currentTime: currentTime,
            durationSeconds: duration > 0 ? duration : nil,
            isPlaying: isPlaying,
            isFinal: false,
            authProvider: authProvider
        )
    }

    /// Pings `videostatsWatchtimeUrl` with the stretch played since the last
    /// report. Throttled to at most one ping per 30 s, except on pause and on
    /// the final report, which always go out.
    func reportWatchtime(
        videoId: String,
        currentTime: TimeInterval,
        durationSeconds: TimeInterval? = nil,
        isPlaying: Bool = true,
        isFinal: Bool = false,
        authProvider: (@Sendable () async -> StreamAuthContext?)? = nil
    ) async {
        guard var state = self.sessions[videoId], let watchtimeURL = state.tracking.watchtimeURL else { return }
        state.lastPosition = currentTime
        if let durationSeconds { state.durationSeconds = durationSeconds }

        let now = Date()
        let paused = !isPlaying || isFinal
        let transitionedToPaused = paused && state.lastIsPlaying
        let throttled = !isFinal && !transitionedToPaused
            && (state.lastReportAt.map { now.timeIntervalSince($0) < Self.throttle } ?? false)
        // Always persist the latest position/duration, even when throttled.
        self.sessions[videoId] = state
        guard !throttled else { return }

        guard let auth = await self.resolveAuth(authProvider ?? state.authProvider) else { return }
        var items = [
            URLQueryItem(name: "ver", value: "2"),
            URLQueryItem(name: "c", value: "WEB_REMIX"),
            URLQueryItem(name: "cpn", value: state.cpn),
            URLQueryItem(name: "st", value: Self.seconds(state.lastReportedPosition)),
            URLQueryItem(name: "et", value: Self.seconds(currentTime)),
            URLQueryItem(name: "cmt", value: Self.seconds(currentTime)),
            URLQueryItem(name: "rt", value: Self.seconds(now.timeIntervalSince(state.startedAt))),
            URLQueryItem(name: "state", value: paused ? "paused" : "playing"),
        ]
        if let durationSeconds = state.durationSeconds {
            items.append(URLQueryItem(name: "len", value: Self.seconds(durationSeconds)))
        }
        if isFinal {
            items.append(URLQueryItem(name: "final", value: "1"))
        }
        guard let url = Self.appending(items, to: watchtimeURL) else { return }
        if await self.ping(url, auth: auth) {
            state.lastReportedPosition = currentTime
            state.lastReportAt = now
            state.lastIsPlaying = isPlaying
            self.sessions[videoId] = state
        }
    }

    /// Flushes a final watchtime ping and clears tracking state for `videoId`.
    func stopReporting(
        videoId: String,
        currentTime: TimeInterval? = nil,
        authProvider: (@Sendable () async -> StreamAuthContext?)? = nil
    ) async {
        guard let state = self.sessions[videoId] else { return }
        let position = currentTime ?? state.lastPosition
        await self.reportWatchtime(
            videoId: videoId,
            currentTime: position,
            durationSeconds: state.durationSeconds,
            isPlaying: false,
            isFinal: true,
            authProvider: authProvider ?? state.authProvider
        )
        self.sessions.removeValue(forKey: videoId)
    }

    // MARK: - Pinging

    private func resolveAuth(
        _ authProvider: (@Sendable () async -> StreamAuthContext?)?
    ) async -> StreamAuthContext? {
        guard let authProvider else { return nil }
        return await authProvider()
    }

    private func ping(_ url: URL, auth: StreamAuthContext) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let timestamp = Int(Date().timeIntervalSince1970)
        let hash = InnerTubeSupport.sapisidHash(sapisid: auth.sapisid, origin: Self.origin, timestamp: timestamp)
        request.setValue(auth.cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue("SAPISIDHASH \(hash)", forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue(Self.origin, forHTTPHeaderField: "X-Origin")
        request.setValue(Self.origin, forHTTPHeaderField: "Referer")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let brandId = auth.brandId {
            request.setValue(brandId, forHTTPHeaderField: "X-Goog-PageId")
        }
        do {
            let (_, response) = try await self.session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                DiagnosticsLogger.player.error("playback report ping answered HTTP \(http.statusCode)")
                return false
            }
            return true
        } catch {
            DiagnosticsLogger.player.error("playback report ping failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Helpers

    /// A 16-character client playback nonce from the web player's alphabet.
    private static func makeCPN() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var generator = SystemRandomNumberGenerator()
        return String((0 ..< 16).map { _ in alphabet[Int.random(in: 0 ..< 64, using: &generator)] })
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.3f", max(0, value))
    }

    private static func appending(_ items: [URLQueryItem], to url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = (components.queryItems ?? []) + items
        return components.url
    }
}
