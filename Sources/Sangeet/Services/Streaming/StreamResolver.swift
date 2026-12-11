import Foundation

/// Resolves a playable stream URL for a video, walking the client ladder:
/// signed-in WEB_REMIX (Premium, high quality) → VISIONOS anonymous (or its HLS
/// rendition) → IOS_PRODUCER → signed-in WEB_REMIX fallback.
actor StreamResolver {
    static let shared = StreamResolver()

    // MARK: - Clients

    private struct ClientSpec {
        let name: String
        let id: String
        let version: String
        let userAgent: String
        let deviceModel: String
        let osName: String
        let osVersion: String
    }

    private static let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    private static let webMusicUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"
    private static let iosProducerUA = "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"

    private static let visionOS = ClientSpec(
        name: "VISIONOS", id: "101", version: "1.02", userAgent: safariUA,
        deviceModel: "RealityDevice17,1", osName: "visionOS", osVersion: "26.5.23O471"
    )
    private static let iosProducer = ClientSpec(
        name: "IOS_PRODUCER", id: "92", version: "0.147.945", userAgent: iosProducerUA,
        deviceModel: "iPhone16,2", osName: "iPhone", osVersion: "18.3.2.22D82"
    )

    private struct RefusalKey: Hashable, Sendable {
        let videoId: String
        let source: StreamSource
    }

    private static let refusalTTL: TimeInterval = 600
    private static let premiumBackoff: TimeInterval = 300
    private static let originalAudioTagMarker = Data([0x05]) + Data("acont".utf8) + Data([0x12, 0x08]) + Data("original".utf8)

    private let session: URLSession
    private var refusals: [RefusalKey: Date] = [:]
    /// Sticky for the session once a visionOS file stream is refused past 1 MiB:
    /// HLS segments aren't cut off there, file ranges are.
    private var preferVisionOSHLS = false
    private var cachedIsPremium: Bool?
    private var premiumBackoffUntil: Date?
    private var warmTask: Task<Void, Never>?

    init() {
        self.session = APISessionConfiguration.sharedSession
    }

    // MARK: - Public API

    func resolveAudio(
        videoId: String,
        preferHighQuality: Bool,
        preferVideo: Bool = false,
        authProvider: @Sendable () async -> StreamAuthContext?
    ) async throws -> ResolvedStream {
        if Task.isCancelled { throw CancellationError() }
        self.pruneRefusals()
        let auth = await authProvider()
        var lastError: (any Error)?

        // a. High-quality signed-in WEB_REMIX — only when the solver is already
        // prepared, so the first song starts fast. Otherwise warm it in the
        // background and go straight to VISIONOS.
        if preferHighQuality, let auth, !self.isRefused(videoId: videoId, source: .webMusic) {
            if await JSCChallengeSolver.shared.isPrepared() {
                if await self.checkIsPremium(auth: auth) {
                    do {
                        return try await self.resolveWebMusic(videoId: videoId, auth: auth, preferVideo: preferVideo)
                    } catch {
                        lastError = error
                        self.recordRefusalIfUnplayable(error, videoId: videoId, source: .webMusic)
                        DiagnosticsLogger.player.error("WEB_REMIX high quality failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            } else {
                self.warmSignedInSolver()
            }
        }

        // b. VISIONOS anonymous (fast path), or its HLS audio rendition.
        let visionSource: StreamSource = self.preferVisionOSHLS ? .visionOSHLS : .visionOS
        if !self.isRefused(videoId: videoId, source: visionSource) {
            do {
                return try await self.resolveVisionOS(videoId: videoId, preferVideo: preferVideo)
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                self.refusals[RefusalKey(videoId: videoId, source: visionSource)] = Date()
                DiagnosticsLogger.player.error("VISIONOS failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // c. IOS_PRODUCER fallback (e.g. Made for Kids, which VISIONOS refuses).
        if !self.isRefused(videoId: videoId, source: .iosProducer) {
            do {
                return try await self.resolveAnonymous(
                    videoId: videoId, client: Self.iosProducer, source: .iosProducer, preferVideo: preferVideo
                )
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                self.refusals[RefusalKey(videoId: videoId, source: .iosProducer)] = Date()
                DiagnosticsLogger.player.error("IOS_PRODUCER failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // d. Signed-in WEB_REMIX fallback (LOGIN_REQUIRED, age-restricted,
        // Premium-only, RSS podcast episodes). Preparing the solver may take a
        // few seconds the first time a new player version appears.
        if let auth, !self.isRefused(videoId: videoId, source: .webMusic) {
            do {
                _ = try await JSCChallengeSolver.shared.prepare()
                return try await self.resolveWebMusic(videoId: videoId, auth: auth, preferVideo: preferVideo)
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                self.recordRefusalIfUnplayable(error, videoId: videoId, source: .webMusic)
                DiagnosticsLogger.player.error("WEB_REMIX fallback failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        if let lastError = lastError as? StreamResolutionError {
            throw lastError
        }
        throw StreamResolutionError.noPlayableFormat(videoId: videoId)
    }

    func markSourceRefused(videoId: String, source: StreamSource) {
        self.refusals[RefusalKey(videoId: videoId, source: source)] = Date()
    }

    /// Flips the session to the visionOS HLS rendition after googlevideo refused
    /// the file stream past 1 MiB.
    func markVisionOSFileStreamRefused() {
        self.preferVisionOSHLS = true
    }

    /// Fires background solver preparation so a later signed-in resolve is fast.
    func warmSignedInSolver() {
        guard self.warmTask == nil else { return }
        self.warmTask = Task { [weak self] in
            _ = try? await JSCChallengeSolver.shared.prepare()
            await self?.clearWarmTask()
        }
    }

    func resetForAccountChange() {
        self.cachedIsPremium = nil
        self.premiumBackoffUntil = nil
        self.refusals.removeAll()
    }

    /// The same googlevideo URL on the second host YouTube names for it: `mn`
    /// lists the host's cluster and a second one, `fvip` which server of that
    /// second one (`rr{fvip}---{mn[1]}`). `nil` for any other URL, and for one
    /// already there. `mn`/`fvip` may be in the query or, for HLS segments, the path.
    nonisolated static func secondHostURL(for url: URL) -> URL? {
        guard let host = url.host, host.hasSuffix(".googlevideo.com") else { return nil }
        let string = url.absoluteString

        func param(_ name: String) -> String? {
            let (path, query) = string.split(separator: "?", maxSplits: 1).count == 2
                ? (String(string.split(separator: "?", maxSplits: 1)[0]), String(string.split(separator: "?", maxSplits: 1)[1]))
                : (string, "")
            if let value = query.split(separator: "&").first(where: { $0.hasPrefix("\(name)=") }) {
                return String(value.dropFirst(name.count + 1))
            }
            let parts = path.split(separator: "/")
            guard let index = parts.firstIndex(where: { $0 == name }), parts.indices.contains(index + 1) else {
                return nil
            }
            return String(parts[index + 1])
        }

        guard let mn = param("mn")?.replacingOccurrences(of: "%2C", with: ",")
            .replacingOccurrences(of: "%2c", with: ",") else { return nil }
        let clusters = mn.split(separator: ",")
        guard clusters.count >= 2 else { return nil }
        let cluster = String(clusters[1])
        guard let server = param("fvip"), !server.isEmpty,
              server.allSatisfy({ $0.isNumber }),
              cluster.hasPrefix("sn-"),
              cluster.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        let nextHost = "rr\(server)---\(cluster).googlevideo.com"
        guard nextHost != host else { return nil }
        guard let range = string.range(of: "//\(host)") else { return nil }
        return URL(string: string.replacingCharacters(in: range, with: "//\(nextHost)"))
    }

    // MARK: - VISIONOS / IOS_PRODUCER (anonymous)

    private func resolveVisionOS(videoId: String, preferVideo: Bool) async throws -> ResolvedStream {
        let response = try await self.anonymousPlayerWithRetry(videoId: videoId, client: Self.visionOS)

        if !self.preferVisionOSHLS {
            if let stream = self.directAudioStream(
                from: response, videoId: videoId, source: .visionOS,
                userAgent: Self.visionOS.userAgent, preferVideo: preferVideo
            ) {
                return stream
            }
        }
        // HLS path: the session prefers it, or no direct AAC URL was offered.
        return try await self.resolveVisionOSHLS(videoId: videoId, response: response, preferVideo: preferVideo)
    }

    private func resolveAnonymous(
        videoId: String, client: ClientSpec, source: StreamSource, preferVideo: Bool
    ) async throws -> ResolvedStream {
        let response = try await self.anonymousPlayerWithRetry(videoId: videoId, client: client)
        if let stream = self.directAudioStream(
            from: response, videoId: videoId, source: source,
            userAgent: client.userAgent, preferVideo: preferVideo
        ) {
            return stream
        }
        throw StreamResolutionError.noPlayableFormat(videoId: videoId)
    }

    private func directAudioStream(
        from response: JSON, videoId: String, source: StreamSource, userAgent: String, preferVideo: Bool
    ) -> ResolvedStream? {
        let formats = response["streamingData"]["adaptiveFormats"].array
        guard let format = Self.audioFormat(formats, itags: [140, 139]),
              let urlString = format["url"].string, let url = URL(string: urlString) else {
            return nil
        }
        DiagnosticsLogger.player.info("\(source.rawValue, privacy: .public): \(videoId, privacy: .public) itag \(format["itag"].int ?? 0)")
        return self.makeStream(
            from: response, videoId: videoId, audioURL: url,
            videoURL: preferVideo ? self.progressiveVideoURL(from: response) : nil,
            isHLS: false, userAgent: userAgent, source: source, format: format
        )
    }

    private func resolveVisionOSHLS(
        videoId: String, response: JSON, preferVideo: Bool
    ) async throws -> ResolvedStream {
        guard let manifestString = response["streamingData"]["hlsManifestUrl"].string,
              let manifestURL = URL(string: manifestString) else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        let formats = response["streamingData"]["adaptiveFormats"].array
        let aacTrackId = Self.audioFormat(formats, itags: [140])?["audioTrack"]["id"].string
        let master = try await self.fetchText(manifestURL, userAgent: Self.visionOS.userAgent)
        guard let rendition = Self.hlsAudioURL(master: master, masterURL: manifestURL, trackId: aacTrackId) else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        DiagnosticsLogger.player.info("visionOS HLS: \(videoId, privacy: .public)")
        return self.makeStream(
            from: response, videoId: videoId, audioURL: rendition,
            videoURL: preferVideo ? manifestURL : nil,
            isHLS: true, userAgent: Self.visionOS.userAgent, source: .visionOSHLS,
            format: Self.audioFormat(formats, itags: [140])
        )
    }

    /// The URI of the master playlist's audio rendition in group "234" (AAC-LC,
    /// the HLS twin of itag 140): the rendition of the chosen audio track when
    /// the video has dubs, else the group's first with a URI.
    private static func hlsAudioURL(master: String, masterURL: URL, trackId: String?) -> URL? {
        let renditions = master.split(separator: "\n").map(String.init).filter {
            $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO")
                && $0.contains("GROUP-ID=\"234\"") && $0.contains("URI=\"")
        }
        func uri(of line: String) -> URL? {
            guard let start = line.range(of: "URI=\"")?.upperBound,
                  let end = line[start...].range(of: "\"") else { return nil }
            let value = String(line[start ..< end.lowerBound])
            return URL(string: value, relativeTo: masterURL)?.absoluteURL ?? URL(string: value)
        }
        if let trackId {
            let wanted = "YT-EXT-AUDIO-CONTENT-ID=\"\(trackId)\""
            if let line = renditions.first(where: { $0.contains(wanted) }), let url = uri(of: line) {
                return url
            }
        }
        guard let first = renditions.first else { return nil }
        return uri(of: first)
    }

    private func anonymousPlayerWithRetry(videoId: String, client: ClientSpec) async throws -> JSON {
        let visitorData = try await VisitorDataProvider.shared.visitorData()
        do {
            return try await self.anonymousPlayer(videoId: videoId, client: client, visitorData: visitorData)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A stale/flagged visitor ID is the usual cause; retry once with a fresh one.
            DiagnosticsLogger.player.error("\(client.name, privacy: .public) player failed (\(error.localizedDescription, privacy: .public)); retrying with fresh visitor data")
            let fresh = try await VisitorDataProvider.shared.visitorData(forceRefresh: true)
            return try await self.anonymousPlayer(videoId: videoId, client: client, visitorData: fresh)
        }
    }

    private func anonymousPlayer(videoId: String, client: ClientSpec, visitorData: String) async throws -> JSON {
        let body: JSON = [
            "context": [
                "client": [
                    "clientName": .string(client.name),
                    "clientVersion": .string(client.version),
                    "deviceMake": "Apple",
                    "deviceModel": .string(client.deviceModel),
                    "userAgent": .string(client.userAgent),
                    "osName": .string(client.osName),
                    "osVersion": .string(client.osVersion),
                    "hl": "en",
                    "gl": "US",
                    "visitorData": .string(visitorData),
                ],
            ],
            "videoId": .string(videoId),
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        let headers = [
            "User-Agent": client.userAgent,
            "X-YouTube-Client-Name": client.id,
            "X-YouTube-Client-Version": client.version,
            "X-Goog-Visitor-Id": visitorData,
            "Origin": "https://www.youtube.com",
        ]
        let response = try await self.postJSON(
            "https://www.youtube.com/youtubei/v1/player?prettyPrint=false", body: body, headers: headers
        )
        return try Self.playable(response)
    }

    // MARK: - WEB_REMIX (signed-in)

    private func resolveWebMusic(
        videoId: String, auth: StreamAuthContext, preferVideo: Bool
    ) async throws -> ResolvedStream {
        let (_, sts) = try await JSCChallengeSolver.shared.prepare()
        let version = await VisitorDataProvider.shared.clientVersion()
        let origin = "https://music.youtube.com"

        let clientObject: [String: JSON] = [
            "clientName": "WEB_REMIX",
            "clientVersion": .string(version),
            "hl": "en",
            "gl": "US",
        ]
        var contextObject: [String: JSON] = ["client": .object(clientObject)]
        if let brandId = auth.brandId {
            contextObject["user"] = ["onBehalfOfUser": .string(brandId)]
        }
        let body: JSON = [
            "context": .object(contextObject),
            "videoId": .string(videoId),
            "playbackContext": [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS",
                    "signatureTimestamp": .number(Double(sts)),
                ],
            ],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]

        var headers = self.authHeaders(auth: auth, origin: origin)
        headers["User-Agent"] = Self.webMusicUA
        headers["X-YouTube-Client-Name"] = "67"
        headers["X-YouTube-Client-Version"] = version
        headers["Origin"] = origin
        headers["X-Origin"] = origin

        let response = try await self.postJSON(
            "https://music.youtube.com/youtubei/v1/player?prettyPrint=false", body: body, headers: headers
        )
        let playable = try Self.playable(response)

        // An RSS podcast episode: the feed's own file, played as-is.
        if playable["videoDetails"]["isExternallyHostedPodcast"].bool == true {
            guard let feedFormat = playable["streamingData"]["formats"][0]["url"].string,
                  let feedURL = URL(string: feedFormat) else {
                throw StreamResolutionError.noPlayableFormat(videoId: videoId)
            }
            return self.makeStream(
                from: playable, videoId: videoId, audioURL: feedURL, videoURL: nil,
                isHLS: false, userAgent: Self.webMusicUA, source: .rssFeed,
                format: playable["streamingData"]["formats"][0]
            )
        }

        let formats = playable["streamingData"]["adaptiveFormats"].array
        guard let format = Self.audioFormat(formats, itags: [141, 140, 139]) else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        DiagnosticsLogger.player.info("web music: \(videoId, privacy: .public) itag \(format["itag"].int ?? 0)")

        let (rawURLString, cipher) = try Self.formatURL(format, videoId: videoId)
        guard let rawURL = URL(string: rawURLString) else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        let query = Self.queryItems(of: rawURL)
        let nChallenge = query.first(where: { $0.name == "n" })?.value
        let solved = try await JSCChallengeSolver.shared.solve(
            nChallenge: nChallenge,
            sigChallenge: cipher?.signature
        )
        guard let finalURL = Self.applyingSolved(
            n: solved.n, sig: solved.sig, sp: cipher?.sp, to: rawURL
        ) else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }

        return self.makeStream(
            from: playable, videoId: videoId, audioURL: finalURL,
            videoURL: preferVideo ? self.progressiveVideoURL(from: playable) : nil,
            isHLS: false, userAgent: Self.webMusicUA, source: .webMusic, format: format
        )
    }

    private struct Cipher {
        let signature: String
        let sp: String
    }

    /// Either a plain `url`, or `signatureCipher` = `s=<challenge>&sp=<param>&url=<url>`.
    private static func formatURL(_ format: JSON, videoId: String) throws -> (String, Cipher?) {
        if let url = format["url"].string {
            return (url, nil)
        }
        guard let cipherString = format["signatureCipher"].string,
              let cipherURL = URLComponents(string: "https://placeholder.invalid/?\(cipherString)"),
              let items = cipherURL.queryItems else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        guard let url = value("url"), let signature = value("s") else {
            throw StreamResolutionError.noPlayableFormat(videoId: videoId)
        }
        return (url, Cipher(signature: signature, sp: value("sp") ?? "signature"))
    }

    private static func queryItems(of url: URL) -> [URLQueryItem] {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    }

    private static func applyingSolved(n: String?, sig: String?, sp: String?, to url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        if let n {
            items = items.map { $0.name == "n" ? URLQueryItem(name: "n", value: n) : $0 }
        }
        if let sig, let sp {
            items.append(URLQueryItem(name: sp, value: sig))
        }
        components.queryItems = items
        return components.url
    }

    // MARK: - Premium check

    /// Whether the account has YouTube Premium, read from the YouTube top bar
    /// logo the way yt-dlp does. Cached per session; 300 s backoff on failure.
    private func checkIsPremium(auth: StreamAuthContext) async -> Bool {
        if let cachedIsPremium = self.cachedIsPremium { return cachedIsPremium }
        if let backoffUntil = self.premiumBackoffUntil, backoffUntil > Date() { return false }
        let version = "2.20260708.00.00"
        let origin = "https://www.youtube.com"
        let body: JSON = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": .string(version),
                    "hl": "en",
                    "gl": "US",
                ],
            ],
            "browseId": "FEwhat_to_watch",
        ]
        var headers = self.authHeaders(auth: auth, origin: origin)
        headers["User-Agent"] = Self.webMusicUA
        headers["X-YouTube-Client-Name"] = "1"
        headers["X-YouTube-Client-Version"] = version
        headers["Origin"] = origin
        headers["X-Origin"] = origin
        do {
            let data = try await self.postRaw(
                "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false", body: body, headers: headers
            )
            let text = String(decoding: data, as: UTF8.self)
            let isPremium = text.contains("YOUTUBE_PREMIUM_LOGO")
                || (text.range(of: "premium", options: .caseInsensitive) != nil
                    && ((try? Self.tooltipSaysPremium(JSON(data: data))) ?? false))
            self.cachedIsPremium = isPremium
            self.premiumBackoffUntil = nil
            return isPremium
        } catch {
            DiagnosticsLogger.player.error("premium check failed: \(error.localizedDescription, privacy: .public)")
            self.premiumBackoffUntil = Date().addingTimeInterval(Self.premiumBackoff)
            return false
        }
    }

    private static func tooltipSaysPremium(_ json: JSON) -> Bool {
        let logo = json["topbar"]["desktopTopbarRenderer"]["logo"]["topbarLogoRenderer"]
        if logo["iconImage"]["iconType"].string == "YOUTUBE_PREMIUM_LOGO" { return true }
        return logo["tooltipText"].string?.lowercased().contains("premium") == true
    }

    // MARK: - Response assembly

    private func makeStream(
        from response: JSON, videoId: String, audioURL: URL, videoURL: URL?,
        isHLS: Bool, userAgent: String, source: StreamSource, format: JSON?
    ) -> ResolvedStream {
        let details = response["videoDetails"]
        let duration = Self.durationSeconds(from: response, format: format)
        let thumbnails = details["thumbnail"]["thumbnails"].array
        let thumbnailURL = thumbnails.last?["url"].string.flatMap(URL.init(string:))
        return ResolvedStream(
            videoId: videoId,
            audioURL: audioURL,
            videoURL: videoURL,
            isHLS: isHLS,
            userAgent: userAgent,
            headers: ["User-Agent": userAgent],
            durationSeconds: duration,
            loudnessDB: format.flatMap { Self.loudness(response: response, format: $0) },
            source: source,
            tracking: Self.trackingURLs(from: response),
            hasVideo: Self.hasVideo(response),
            title: details["title"].string,
            artist: details["author"].string,
            thumbnailURL: thumbnailURL,
            bitrateKbps: Self.bitrateKbps(from: format, isHLS: isHLS, source: source),
            codecLabel: Self.codecLabel(from: format, isHLS: isHLS, source: source)
        )
    }

    private static func bitrateKbps(from format: JSON?, isHLS _: Bool, source _: StreamSource) -> Int? {
        if let bps = format?["averageBitrate"].int ?? format?["bitrate"].int, bps > 0 {
            let kbps = bps / 1000
            if kbps > 0 { return kbps }
        }
        return switch format?["itag"].int {
        case 141: 256
        case 140: 128
        case 139: 48
        default: nil
        }
    }

    private static func codecLabel(from format: JSON?, isHLS: Bool, source: StreamSource) -> String? {
        if source == .rssFeed { return "Podcast" }
        if isHLS || source == .visionOSHLS { return "HLS AAC" }
        guard let format else { return nil }
        let codec = [format["audioCodec"].string, format["mimeType"].string]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        switch format["itag"].int {
        case 139:
            return "HE-AAC"
        case 140, 141:
            return "AAC"
        default:
            break
        }
        if codec.contains("mp4a.40.5") { return "HE-AAC" }
        if codec.contains("mp4a.40.2") { return "AAC" }
        if codec.contains("mp4a") { return "AAC" }
        return nil
    }

    private static func trackingURLs(from response: JSON) -> PlaybackTrackingURLs? {
        let tracking = response["playbackTracking"]
        let playback = tracking["videostatsPlaybackUrl"]["baseUrl"].string.flatMap(URL.init(string:))
        let watchtime = tracking["videostatsWatchtimeUrl"]["baseUrl"].string.flatMap(URL.init(string:))
        guard playback != nil || watchtime != nil else { return nil }
        return PlaybackTrackingURLs(playbackURL: playback, watchtimeURL: watchtime)
    }

    private static func hasVideo(_ response: JSON) -> Bool {
        let streaming = response["streamingData"]
        let all = streaming["formats"].array + streaming["adaptiveFormats"].array
        return all.contains { $0["mimeType"].string?.hasPrefix("video/") == true }
    }

    private static func durationSeconds(from response: JSON, format: JSON?) -> TimeInterval? {
        if let ms = Double(format?["approxDurationMs"].string ?? ""), ms > 0 {
            return ms / 1000
        }
        if let seconds = response["videoDetails"]["lengthSeconds"].double, seconds > 0 {
            return seconds
        }
        return nil
    }

    /// Loudness in dB above YouTube's -14 LUFS target, falling back to the
    /// track-level figure in `playerConfig.audioConfig`.
    private static func loudness(response: JSON, format: JSON) -> Float? {
        if let value = format["loudnessDb"].double { return Float(value) }
        let config = response["playerConfig"]["audioConfig"]
        guard let track = config["trackAbsoluteLoudnessLkfs"].double
            ?? config["perceptualLoudnessDb"].double else { return nil }
        let target = config["loudnessTargetLkfs"].double ?? -14
        return Float(track - target)
    }

    /// Progressive MP4 (itag 22/18) from `formats`, else the HLS manifest.
    private func progressiveVideoURL(from response: JSON) -> URL? {
        let formats = response["streamingData"]["formats"].array
        for itag in [22, 18] {
            if let format = formats.first(where: { $0["itag"].int == itag }),
               let urlString = format["url"].string, let url = URL(string: urlString) {
                return url
            }
        }
        return response["streamingData"]["hlsManifestUrl"].string.flatMap(URL.init(string:))
    }

    // MARK: - Format picking

    /// The audio format with one of `itags` (best first), in the video's own
    /// language: original track via `xtags`, else the default track, else first.
    private static func audioFormat(_ formats: [JSON], itags: [Int]) -> JSON? {
        for itag in itags {
            let same = formats.filter { $0["itag"].int == itag }
            if let original = same.first(where: { isOriginal($0["xtags"].string) }) { return original }
            if let defaults = same.first(where: { $0["audioTrack"]["audioIsDefault"].bool == true }) { return defaults }
            if let first = same.first { return first }
        }
        return nil
    }

    /// `xtags` (URL-safe base64 of a protobuf of key/value pairs) holds
    /// `acont=original` for the original audio track.
    private static func isOriginal(_ xtags: String?) -> Bool {
        guard let xtags else { return false }
        let pair = Self.originalAudioTagMarker
        guard let decoded = Self.base64URLDecode(xtags), decoded.count >= pair.count else { return false }
        return (0 ... decoded.count - pair.count).contains {
            decoded[$0 ..< $0 + pair.count] == pair
        }
    }

    private static func base64URLDecode(_ value: String) -> Data? {
        var text = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        return Data(base64Encoded: text, options: [.ignoreUnknownCharacters])
    }

    // MARK: - HTTP

    private func postJSON(_ urlString: String, body: JSON, headers: [String: String]) async throws -> JSON {
        let data = try await self.postRaw(urlString, body: body, headers: headers)
        do {
            return try JSON(data: data)
        } catch {
            throw StreamResolutionError.network("Unparseable response from \(urlString): \(error.localizedDescription)")
        }
    }

    private func postRaw(_ urlString: String, body: JSON, headers: [String: String]) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw StreamResolutionError.network("Invalid URL \(urlString)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try body.data()
        do {
            let (data, response) = try await self.session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                throw StreamResolutionError.network("HTTP \(http.statusCode) from \(urlString)")
            }
            return data
        } catch let error as StreamResolutionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StreamResolutionError.network(error.localizedDescription)
        }
    }

    private func fetchText(_ url: URL, userAgent: String) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await self.session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                throw StreamResolutionError.network("HTTP \(http.statusCode) fetching the HLS manifest")
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw StreamResolutionError.network("Unreadable HLS manifest")
            }
            return text
        } catch let error as StreamResolutionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StreamResolutionError.network(error.localizedDescription)
        }
    }

    private static func playable(_ response: JSON) throws -> JSON {
        let status = response["playabilityStatus"]
        let statusString = status["status"].string ?? "UNPLAYABLE"
        guard statusString == "OK" else {
            throw StreamResolutionError.unplayable(
                status: statusString,
                reason: status["reason"].string ?? "no reason given"
            )
        }
        return response
    }

    private func authHeaders(auth: StreamAuthContext, origin: String) -> [String: String] {
        let timestamp = Int(Date().timeIntervalSince1970)
        let hash = InnerTubeSupport.sapisidHash(sapisid: auth.sapisid, origin: origin, timestamp: timestamp)
        var headers = [
            "Cookie": auth.cookieHeader,
            "Authorization": "SAPISIDHASH \(hash)",
            "X-Goog-AuthUser": "0",
        ]
        if let brandId = auth.brandId {
            headers["X-Goog-PageId"] = brandId
        }
        return headers
    }

    // MARK: - Refusals and warm-up bookkeeping

    private func recordRefusalIfUnplayable(_ error: any Error, videoId: String, source: StreamSource) {
        if let streamError = error as? StreamResolutionError, case .unplayable = streamError {
            self.refusals[RefusalKey(videoId: videoId, source: source)] = Date()
        }
    }

    private func isRefused(videoId: String, source: StreamSource) -> Bool {
        guard let refusedAt = self.refusals[RefusalKey(videoId: videoId, source: source)] else { return false }
        return Date().timeIntervalSince(refusedAt) < Self.refusalTTL
    }

    private func pruneRefusals() {
        let now = Date()
        self.refusals = self.refusals.filter { now.timeIntervalSince($0.value) < Self.refusalTTL }
    }

    private func clearWarmTask() {
        self.warmTask = nil
    }
}
