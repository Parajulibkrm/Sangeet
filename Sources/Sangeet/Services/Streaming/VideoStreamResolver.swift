import Foundation

struct ResolvedVideoStream: Sendable, Equatable {
    let videoId: String
    let streamURL: URL
    let isHLS: Bool
    let userAgent: String
    let headers: [String: String]
    let durationSeconds: TimeInterval?
    let title: String?
    let isLive: Bool
    let storyboardSpec: String?
    let captionTracks: [YouTubeCaptionTrack]
    let qualityLevels: [String]
    let audioTracks: [YouTubeAudioTrack]
    let activeAudioTrackID: String?
    let tracking: PlaybackTrackingURLs?
}

/// Resolves a Regular YouTube video to a single native-playable stream URL:
/// the VISIONOS client's HLS master manifest first (native adaptive
/// H.264/HEVC + AAC through AVPlayer/VideoToolbox), falling back to
/// IOS_PRODUCER (Made-for-Kids) and signed-in WEB_REMIX (age-restricted).
actor VideoStreamResolver {
    static let shared = VideoStreamResolver()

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

    private static let originalAudioTagMarker = Data([0x05]) + Data("acont".utf8) + Data([0x12, 0x08]) + Data("original".utf8)

    private let session: URLSession

    init() {
        self.session = APISessionConfiguration.sharedSession
    }

    // MARK: - Public API

    func resolveVideo(
        videoId: String,
        authProvider: @Sendable () async -> StreamAuthContext?
    ) async throws -> ResolvedVideoStream {
        if Task.isCancelled { throw CancellationError() }
        var lastError: (any Error)?

        // Primary: VISIONOS anonymous — its HLS manifest is the native path.
        do {
            let response = try await self.anonymousPlayerWithRetry(videoId: videoId, client: Self.visionOS)
            return try await self.videoStream(
                from: response, videoId: videoId, userAgent: Self.visionOS.userAgent
            )
        } catch {
            if error is CancellationError { throw error }
            lastError = error
            DiagnosticsLogger.player.error("VISIONOS video failed: \(error.localizedDescription, privacy: .public)")
        }

        let status = Self.unplayableStatus(of: lastError)
        if status == "LOGIN_REQUIRED" {
            // Age-restricted: only a signed-in WEB_REMIX resolve can play it.
            if let auth = await authProvider() {
                do {
                    return try await self.resolveWebMusic(videoId: videoId, auth: auth)
                } catch {
                    if error is CancellationError { throw error }
                    lastError = error
                    DiagnosticsLogger.player.error("WEB_REMIX video fallback failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            // ...and IOS_PRODUCER as a last anonymous attempt.
            do {
                let response = try await self.anonymousPlayerWithRetry(videoId: videoId, client: Self.iosProducer)
                return try await self.videoStream(
                    from: response, videoId: videoId, userAgent: Self.iosProducer.userAgent
                )
            } catch {
                if error is CancellationError { throw error }
                lastError = error
            }
        } else {
            // UNPLAYABLE / ERROR (e.g. Made-for-Kids): IOS_PRODUCER next.
            do {
                let response = try await self.anonymousPlayerWithRetry(videoId: videoId, client: Self.iosProducer)
                return try await self.videoStream(
                    from: response, videoId: videoId, userAgent: Self.iosProducer.userAgent
                )
            } catch {
                if error is CancellationError { throw error }
                lastError = error
                DiagnosticsLogger.player.error("IOS_PRODUCER video failed: \(error.localizedDescription, privacy: .public)")
            }
            // Signed-in WEB_REMIX as the final fallback.
            if let auth = await authProvider() {
                do {
                    return try await self.resolveWebMusic(videoId: videoId, auth: auth)
                } catch {
                    if error is CancellationError { throw error }
                    lastError = error
                    DiagnosticsLogger.player.error("WEB_REMIX video fallback failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }

        if let lastError = lastError as? StreamResolutionError {
            throw lastError
        }
        throw StreamResolutionError.noPlayableFormat(videoId: videoId)
    }

    // MARK: - Quality mapping (pure, unit-testable)

    /// YouTube quality strings available in an HLS master manifest, parsed
    /// from `#EXT-X-STREAM-INF:...RESOLUTION=WxH` lines, highest first,
    /// deduplicated, with `"auto"` last.
    nonisolated static func qualityLevels(fromHLSManifest manifest: String) -> [String] {
        var heights = Set<Int>()
        for line in manifest.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.hasPrefix("#EXT-X-STREAM-INF"), let range = line.range(of: "RESOLUTION=") else { continue }
            let value = line[range.upperBound...]
            let parts = value.split(separator: "x", maxSplits: 1)
            guard parts.count == 2, let height = Int(parts[1].prefix(while: { $0.isNumber })) else { continue }
            heights.insert(height)
        }
        return self.qualityLevels(fromHeights: heights)
    }

    private nonisolated static func qualityLevels(fromHeights heights: some Collection<Int>) -> [String] {
        let ladder: [(minHeight: Int, level: String)] = [
            (2160, "hd2160"), (1440, "hd1440"), (1080, "hd1080"), (720, "hd720"),
            (480, "large"), (360, "medium"), (240, "small"), (0, "tiny"),
        ]
        var levels: [String] = []
        for height in heights.sorted(by: >) {
            guard let match = ladder.first(where: { height >= $0.minHeight }) else { continue }
            if !levels.contains(match.level) {
                levels.append(match.level)
            }
        }
        levels.append("auto")
        return levels
    }

    /// The maximum resolution AVPlayer should decode for a YouTube quality
    /// level. `"auto"` (and unknown levels) mean unconstrained (`CGSize.zero`).
    nonisolated static func maxResolution(forQualityLevel level: String) -> CGSize {
        switch level {
        case "highres": CGSize(width: 7680, height: 4320)
        case "hd2880": CGSize(width: 5120, height: 2880)
        case "hd2160": CGSize(width: 3840, height: 2160)
        case "hd1440": CGSize(width: 2560, height: 1440)
        case "hd1080": CGSize(width: 1920, height: 1080)
        case "hd720": CGSize(width: 1280, height: 720)
        case "large": CGSize(width: 854, height: 480)
        case "medium": CGSize(width: 640, height: 360)
        case "small": CGSize(width: 426, height: 240)
        case "tiny": CGSize(width: 256, height: 144)
        default: CGSize(width: 0, height: 0)
        }
    }

    // MARK: - Stream assembly

    private func videoStream(
        from response: JSON, videoId: String, userAgent: String
    ) async throws -> ResolvedVideoStream {
        let streaming = response["streamingData"]

        // Primary: the HLS master manifest — AVPlayer adapts 144p–1080p+.
        if let manifestString = streaming["hlsManifestUrl"].string,
           let manifestURL = URL(string: manifestString)
        {
            var qualityLevels = ["auto"]
            if let master = try? await self.fetchText(manifestURL, userAgent: userAgent, timeout: 5) {
                qualityLevels = Self.qualityLevels(fromHLSManifest: master)
            }
            DiagnosticsLogger.player.info("visionOS HLS video: \(videoId, privacy: .public)")
            return self.makeStream(
                from: response, videoId: videoId, streamURL: manifestURL, isHLS: true,
                userAgent: userAgent, qualityLevels: qualityLevels
            )
        }

        // Fallback: best progressive MP4 (itag 22 → 18) with a plain `url`.
        let formats = streaming["formats"].array
        for itag in [22, 18] {
            if let format = formats.first(where: { $0["itag"].int == itag }),
               let urlString = format["url"].string, let url = URL(string: urlString)
            {
                let heights = formats.compactMap { $0["height"].int }
                return self.makeStream(
                    from: response, videoId: videoId, streamURL: url, isHLS: false,
                    userAgent: userAgent,
                    qualityLevels: heights.isEmpty ? ["auto"] : Self.qualityLevels(fromHeights: heights)
                )
            }
        }
        throw StreamResolutionError.noPlayableFormat(videoId: videoId)
    }

    private func makeStream(
        from response: JSON, videoId: String, streamURL: URL, isHLS: Bool,
        userAgent: String, qualityLevels: [String]
    ) -> ResolvedVideoStream {
        let details = response["videoDetails"]
        let duration = details["lengthSeconds"].double.flatMap { $0 > 0 ? $0 : nil }
        let (audioTracks, activeAudioTrackID) = Self.audioTracks(from: response)
        return ResolvedVideoStream(
            videoId: videoId,
            streamURL: streamURL,
            isHLS: isHLS,
            userAgent: userAgent,
            headers: ["User-Agent": userAgent],
            durationSeconds: duration,
            title: details["title"].string,
            isLive: details["isLiveContent"].bool ?? false,
            storyboardSpec: response["storyboards"]["playerStoryboardSpecRenderer"]["spec"].string,
            captionTracks: Self.captionTracks(from: response),
            qualityLevels: qualityLevels,
            audioTracks: audioTracks,
            activeAudioTrackID: activeAudioTrackID,
            tracking: Self.trackingURLs(from: response)
        )
    }

    private static func captionTracks(from response: JSON) -> [YouTubeCaptionTrack] {
        let tracks = response["captions"]["playerCaptionsTracklistRenderer"]["captionTracks"].array
        return tracks.compactMap { track in
            guard let code = track["languageCode"].string, !code.isEmpty else { return nil }
            let name = track["name"]["simpleText"].string
                ?? track["name"]["runs"][0]["text"].string
                ?? code
            return YouTubeCaptionTrack(languageCode: code, displayName: name)
        }
    }

    private static func audioTracks(from response: JSON) -> (tracks: [YouTubeAudioTrack], activeID: String?) {
        let formats = response["streamingData"]["adaptiveFormats"].array
        var tracks: [YouTubeAudioTrack] = []
        var seen = Set<String>()
        var activeID: String?
        for format in formats {
            let audioTrack = format["audioTrack"]
            guard let id = audioTrack["id"].string, !id.isEmpty, !seen.contains(id) else { continue }
            seen.insert(id)
            let displayName = audioTrack["displayName"].string ?? id
            let lowered = displayName.lowercased()
            let isOriginal = Self.isOriginal(format["xtags"].string)
                || lowered.contains("original")
            let isAutoDubbed = lowered.contains("auto-dubbed") || lowered.contains("auto dubbed")
            tracks.append(YouTubeAudioTrack(
                id: id, displayName: displayName,
                isOriginal: isOriginal, isAutoDubbed: isAutoDubbed
            ))
            if activeID == nil, isOriginal {
                activeID = id
            } else if activeID == nil, audioTrack["audioIsDefault"].bool == true {
                activeID = id
            }
        }
        if activeID == nil {
            activeID = tracks.first(where: { $0.isOriginal })?.id ?? tracks.first?.id
        }
        return (tracks, activeID)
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

    private static func trackingURLs(from response: JSON) -> PlaybackTrackingURLs? {
        let tracking = response["playbackTracking"]
        let playback = tracking["videostatsPlaybackUrl"]["baseUrl"].string.flatMap(URL.init(string:))
        let watchtime = tracking["videostatsWatchtimeUrl"]["baseUrl"].string.flatMap(URL.init(string:))
        guard playback != nil || watchtime != nil else { return nil }
        return PlaybackTrackingURLs(playbackURL: playback, watchtimeURL: watchtime)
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

    private static func unplayableStatus(of error: (any Error)?) -> String? {
        guard let streamError = error as? StreamResolutionError,
              case let .unplayable(status, _) = streamError
        else { return nil }
        return status
    }

    // MARK: - Anonymous clients (VISIONOS / IOS_PRODUCER)

    private func anonymousPlayerWithRetry(videoId: String, client: ClientSpec) async throws -> JSON {
        let visitorData = try await VisitorDataProvider.shared.visitorData()
        do {
            return try await self.anonymousPlayer(videoId: videoId, client: client, visitorData: visitorData)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A stale/flagged visitor ID is the usual cause; retry once fresh.
            DiagnosticsLogger.player.error("\(client.name, privacy: .public) video player failed (\(error.localizedDescription, privacy: .public)); retrying with fresh visitor data")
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

    // MARK: - WEB_REMIX (signed-in fallback)

    private func resolveWebMusic(videoId: String, auth: StreamAuthContext) async throws -> ResolvedVideoStream {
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

        if let manifestString = playable["streamingData"]["hlsManifestUrl"].string,
           let manifestURL = URL(string: manifestString)
        {
            var qualityLevels = ["auto"]
            if let master = try? await self.fetchText(manifestURL, userAgent: Self.webMusicUA, timeout: 5) {
                qualityLevels = Self.qualityLevels(fromHLSManifest: master)
            }
            return self.makeStream(
                from: playable, videoId: videoId, streamURL: manifestURL, isHLS: true,
                userAgent: Self.webMusicUA, qualityLevels: qualityLevels
            )
        }

        // Progressive MP4 (itag 22 → 18), solving its `n`/`sig` challenges.
        let formats = playable["streamingData"]["formats"].array
        for itag in [22, 18] {
            guard let format = formats.first(where: { $0["itag"].int == itag }) else { continue }
            let (rawURLString, cipher) = try Self.formatURL(format, videoId: videoId)
            guard let rawURL = URL(string: rawURLString) else { continue }
            let query = Self.queryItems(of: rawURL)
            let nChallenge = query.first(where: { $0.name == "n" })?.value
            let solved = try await JSCChallengeSolver.shared.solve(
                nChallenge: nChallenge,
                sigChallenge: cipher?.signature
            )
            guard let finalURL = Self.applyingSolved(
                n: solved.n, sig: solved.sig, sp: cipher?.sp, to: rawURL
            ) else { continue }
            let heights = formats.compactMap { $0["height"].int }
            return self.makeStream(
                from: playable, videoId: videoId, streamURL: finalURL, isHLS: false,
                userAgent: Self.webMusicUA,
                qualityLevels: heights.isEmpty ? ["auto"] : Self.qualityLevels(fromHeights: heights)
            )
        }
        throw StreamResolutionError.noPlayableFormat(videoId: videoId)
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

    private func fetchText(_ url: URL, userAgent: String, timeout: TimeInterval) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = timeout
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
}
