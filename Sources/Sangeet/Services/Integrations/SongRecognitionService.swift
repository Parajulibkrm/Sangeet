import AVFoundation
import Foundation
import Observation
import os

struct RecognizedTrack: Equatable, Sendable {
    let title: String
    let artist: String
}

enum ShazamDiscoveryError: Error, Equatable {
    case rateLimited(retryAfterSeconds: Int)
    case networkError(String)
}

enum ShazamDiscoveryClient {
    private static let userAgent = "Dalvik/2.1.0 (Linux; U; Android 6.0.1; SM-G920F Build/MMB29K)"

    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration)
    }()

    static func identify(signature: AcousticSignature, session: URLSession? = nil) async throws -> RecognizedTrack? {
        let session = session ?? Self.defaultSession
        let urlString =
            "https://amp.shazam.com/discovery/v5/en/US/android/-/tag/"
            + "\(UUID().uuidString.uppercased())/\(UUID().uuidString.lowercased())"
            + "?sync=true&webv3=true&sampling=true&connected=&shazamapiversion=v3&sharehub=true&video=v3"
        guard let url = URL(string: urlString) else {
            throw ShazamDiscoveryError.networkError("Recognition service URL is invalid.")
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let body: [String: Any] = [
            "geolocation": [
                "altitude": 300,
                "latitude": 45,
                "longitude": 2,
            ],
            "signature": [
                "samplems": signature.durationMs,
                "timestamp": nowMs,
                "uri": signature.toURI(),
            ],
            "timestamp": nowMs,
            "timezone": TimeZone.current.identifier,
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("en_US", forHTTPHeaderField: "Content-Language")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as ShazamDiscoveryError {
            throw error
        } catch {
            throw ShazamDiscoveryError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ShazamDiscoveryError.networkError("Recognition service returned an invalid response.")
        }

        if httpResponse.statusCode == 429 {
            var retryAfter = 60
            if let header = httpResponse.value(forHTTPHeaderField: "Retry-After"),
               let seconds = Int(header.trimmingCharacters(in: .whitespaces))
            {
                retryAfter = seconds
            }
            retryAfter = min(max(retryAfter, 10), 3600)
            throw ShazamDiscoveryError.rateLimited(retryAfterSeconds: retryAfter)
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            throw ShazamDiscoveryError.networkError(
                "Recognition service returned HTTP \(httpResponse.statusCode)."
            )
        }

        return Self.parseDiscoveryResponse(data)
    }

    nonisolated static func parseDiscoveryResponse(_ data: Data) -> RecognizedTrack? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let track = dictionary["track"] as? [String: Any],
              let title = track["title"] as? String,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let artist = track["subtitle"] as? String ?? ""
        return RecognizedTrack(title: title, artist: artist)
    }
}

enum AudDRecognitionClient {
    private static let logger = Logger(subsystem: "com.sertacozercan.Kaset", category: "SongRecognition.AudD")

    nonisolated static func encodePCM16WAV(samples: [Float], sampleRate: UInt32 = 16_000) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var data = Data()
        data.reserveCapacity(44 + samples.count * 2)

        func appendASCII(_ string: String) {
            data.append(contentsOf: string.utf8)
        }

        func appendUInt16LE(_ value: UInt16) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
        }

        func appendUInt32LE(_ value: UInt32) {
            data.append(UInt8(value & 0xFF))
            data.append(UInt8((value >> 8) & 0xFF))
            data.append(UInt8((value >> 16) & 0xFF))
            data.append(UInt8((value >> 24) & 0xFF))
        }

        appendASCII("RIFF")
        appendUInt32LE(36 + dataSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32LE(16)
        appendUInt16LE(1)
        appendUInt16LE(1)
        appendUInt32LE(sampleRate)
        appendUInt32LE(sampleRate * 2)
        appendUInt16LE(2)
        appendUInt16LE(16)
        appendASCII("data")
        appendUInt32LE(dataSize)

        for sample in samples {
            let int16Sample: Int16 = sample.isFinite
                ? Int16(clamping: Int(max(-1.0, min(1.0, sample)) * 32767.0))
                : 0
            appendUInt16LE(UInt16(bitPattern: int16Sample))
        }

        return data
    }

    nonisolated static func normalizeForRecognition(
        _ samples: [Float],
        targetPeak: Float = 0.75,
        maxGain: Float = 24.0
    ) -> [Float] {
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            peak = max(peak, abs(sample))
        }
        guard peak > 0.002, peak < targetPeak else {
            return samples
        }
        let gain = min(targetPeak / peak, maxGain)
        return samples.map { sample in
            guard sample.isFinite else { return 0 }
            return max(-1.0, min(1.0, sample * gain))
        }
    }

    nonisolated static func parseResponse(_ data: Data) -> RecognizedTrack? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any],
              let status = dictionary["status"] as? String,
              status == "success",
              let result = dictionary["result"] as? [String: Any],
              let title = result["title"] as? String
        else { return nil }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }
        let artist = result["artist"] as? String ?? ""
        return RecognizedTrack(title: trimmedTitle, artist: artist)
    }

    static func identify(samples16k: [Float], apiToken: String, session: URLSession? = nil) async throws -> RecognizedTrack? {
        let trailingCount = min(samples16k.count, 16_000 * 6)
        let trailingSamples = Array(samples16k.suffix(trailingCount))
        let normalizedSamples = Self.normalizeForRecognition(trailingSamples)
        let wavData = Self.encodePCM16WAV(samples: normalizedSamples)

        let trimmedToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveToken = trimmedToken.isEmpty ? "test" : trimmedToken

        let urlSession: URLSession
        if let session {
            urlSession = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 10
            urlSession = URLSession(configuration: configuration)
        }

        guard let url = URL(string: "https://api.audd.io/") else {
            Self.logger.warning("AudD recognition URL is invalid.")
            return nil
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func appendBodyASCII(_ string: String) {
            body.append(contentsOf: string.utf8)
        }

        appendBodyASCII("--\(boundary)\r\n")
        appendBodyASCII("Content-Disposition: form-data; name=\"api_token\"\r\n\r\n")
        appendBodyASCII("\(effectiveToken)\r\n")
        appendBodyASCII("--\(boundary)\r\n")
        appendBodyASCII("Content-Disposition: form-data; name=\"file\"; filename=\"sample.wav\"\r\n")
        appendBodyASCII("Content-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        appendBodyASCII("\r\n")
        appendBodyASCII("--\(boundary)--\r\n")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let (data, response) = try await urlSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            Self.logger.warning("AudD recognition returned an invalid response.")
            return nil
        }

        guard httpResponse.statusCode == 200 else {
            Self.logger.warning("AudD recognition returned HTTP \(httpResponse.statusCode, privacy: .public).")
            return nil
        }

        let track = Self.parseResponse(data)
        if track == nil {
            Self.logger.warning("AudD recognition returned no match.")
        }
        return track
    }
}

@MainActor
@Observable
final class SongRecognitionService {
    enum State: Equatable {
        case idle
        case requestingPermission
        case listening(elapsedSeconds: Double)
        case identifying
        case searchingYouTube(title: String, artist: String)
        case matched(recognizedTitle: String, recognizedArtist: String, song: Song?)
        case noMatch
        case error(String)
    }

    private(set) var state: State = .idle
    private(set) var inputLevel: Float = 0

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var client: (any YTMusicClientProtocol)?
    @ObservationIgnored private var didAttemptAudDFallback = false

    /// Audio captured by the tap lives behind a lock so the CoreAudio
    /// callback never touches `@MainActor` state.
    private struct CaptureState: Sendable {
        var samples16k: [Float] = []
        var resampler = MonoResampler16k()
    }

    @ObservationIgnored private let captureLock = OSAllocatedUnfairLock(initialState: CaptureState())

    private static let logger = Logger(subsystem: "com.sertacozercan.Kaset", category: "SongRecognition")
    private static let microphoneDeniedMessage =
        "Microphone access is required to identify songs. Enable Sangeet in System Settings → Privacy & Security → Microphone."
    private static let listenDuration: Double = 12.0
    private static let attemptTimes: [Double] = [4.0, 8.0, 12.0]

    // MARK: - Public

    func startListening(client: any YTMusicClientProtocol) {
        self.tearDownActivity()
        self.client = client

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            self.beginListening()
        case .notDetermined:
            self.state = .requestingPermission
            self.permissionTask = Task { @MainActor [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self, !Task.isCancelled else { return }
                if granted {
                    self.beginListening()
                } else {
                    self.state = .error(Self.microphoneDeniedMessage)
                }
            }
        case .denied, .restricted:
            self.state = .error(Self.microphoneDeniedMessage)
        @unknown default:
            self.state = .error(Self.microphoneDeniedMessage)
        }
    }

    func stop() {
        self.tearDownActivity()
        self.state = .idle
    }

    // MARK: - Private

    private func tearDownActivity() {
        self.permissionTask?.cancel()
        self.permissionTask = nil
        self.recognitionTask?.cancel()
        self.recognitionTask = nil
        self.stopAudioEngine()
        self.inputLevel = 0
        self.didAttemptAudDFallback = false
    }

    private func stopAudioEngine() {
        if let audioEngine = self.audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        self.audioEngine = nil
        self.inputLevel = 0
    }

    private func beginListening() {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            self.state = .error("No microphone input device is available.")
            return
        }

        self.captureLock.withLock { $0 = CaptureState() }
        self.didAttemptAudDFallback = false

        Self.installAudioTap(on: inputNode, format: format, captureLock: self.captureLock) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, case .listening = self.state else { return }
                self.inputLevel = level
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            Self.logger.error("Could not start microphone: \(error.localizedDescription, privacy: .public)")
            self.state = .error("Could not start the microphone: \(error.localizedDescription)")
            return
        }

        self.audioEngine = engine
        self.state = .listening(elapsedSeconds: 0)

        let startDate = Date()
        self.recognitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var nextAttemptIndex = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let elapsed = Date().timeIntervalSince(startDate)

                if elapsed < Self.listenDuration, case .listening = self.state {
                    self.state = .listening(elapsedSeconds: elapsed)
                }

                if nextAttemptIndex < Self.attemptTimes.count,
                   elapsed >= Self.attemptTimes[nextAttemptIndex]
                {
                    let isFinal = nextAttemptIndex == Self.attemptTimes.count - 1
                    nextAttemptIndex += 1
                    let finished = await self.processAttempt(isFinal: isFinal, elapsedSeconds: elapsed)
                    if finished { return }
                }
            }
        }
    }

    /// Whether the AudD cloud fallback should run for this attempt: only on
    /// the 8s or 12s (final) attempt, with at least 5s of audio captured,
    /// and — to respect the built-in trial token quota — only once per
    /// session unless the user configured a custom token or the 8s attempt
    /// never ran (e.g. insufficient audio at 8s).
    private func shouldAttemptAudDFallback(
        isFinal: Bool,
        elapsedSeconds: Double,
        snapshotCount: Int
    ) -> Bool {
        guard snapshotCount >= 16_000 * 5 else { return false }
        guard isFinal || elapsedSeconds >= 7.9 else { return false }
        if self.didAttemptAudDFallback && isFinal {
            let token = SettingsManager.shared.auddAPIToken
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { return false }
        }
        return true
    }

    private func attemptAudDFallback(snapshot: [Float]) async -> RecognizedTrack? {
        self.didAttemptAudDFallback = true
        do {
            let track = try await AudDRecognitionClient.identify(
                samples16k: snapshot,
                apiToken: SettingsManager.shared.auddAPIToken
            )
            if track == nil {
                Self.logger.warning("AudD recognition returned no match.")
            }
            return track
        } catch {
            Self.logger.warning("AudD recognition failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Runs one identification attempt. Returns `true` when listening should
    /// end (match, rate limit, or a final failure); `false` when the loop
    /// should keep listening for the next attempt.
    private func processAttempt(isFinal: Bool, elapsedSeconds: Double) async -> Bool {
        if isFinal {
            self.stopAudioEngine()
            self.state = .identifying
        }

        let snapshot = self.captureLock.withLock { $0.samples16k }
        guard snapshot.count >= 32_000 else {
            if isFinal {
                self.state = .noMatch
                return true
            }
            self.state = .listening(elapsedSeconds: elapsedSeconds)
            return false
        }

        var peak: Float = 0
        for sample in snapshot where sample.isFinite {
            peak = max(peak, abs(sample))
        }
        guard peak > 0.002 else {
            if isFinal {
                self.state = .noMatch
                return true
            }
            self.state = .listening(elapsedSeconds: elapsedSeconds)
            return false
        }

        if !isFinal {
            self.state = .identifying
        }

        let normalizedSnapshot = AudDRecognitionClient.normalizeForRecognition(snapshot)
        let signature = await Task.detached(priority: .userInitiated) {
            AcousticSignature.fromSamples(normalizedSnapshot)
        }.value
        guard !Task.isCancelled else { return true }

        let mayAttemptAudD = self.shouldAttemptAudDFallback(
            isFinal: isFinal,
            elapsedSeconds: elapsedSeconds,
            snapshotCount: snapshot.count
        )

        var track: RecognizedTrack?

        if signature.peakCount > 0 {
            do {
                track = try await ShazamDiscoveryClient.identify(signature: signature)
            } catch let error as ShazamDiscoveryError {
                switch error {
                case let .rateLimited(retryAfterSeconds):
                    if mayAttemptAudD {
                        track = await self.attemptAudDFallback(snapshot: snapshot)
                    }
                    if track == nil {
                        self.stopAudioEngine()
                        self.state = .error(
                            "Song recognition is temporarily busy. Please try again in \(retryAfterSeconds) seconds."
                        )
                        return true
                    }
                case let .networkError(message):
                    Self.logger.error("Discovery request failed: \(message, privacy: .public)")
                    if mayAttemptAudD {
                        track = await self.attemptAudDFallback(snapshot: snapshot)
                    }
                    if track == nil {
                        if isFinal {
                            self.state = .error(message)
                            return true
                        }
                        self.state = .listening(elapsedSeconds: elapsedSeconds)
                        return false
                    }
                }
            } catch {
                Self.logger.error("Discovery request failed: \(error.localizedDescription, privacy: .public)")
                if mayAttemptAudD {
                    track = await self.attemptAudDFallback(snapshot: snapshot)
                }
                if track == nil {
                    if isFinal {
                        self.state = .error(error.localizedDescription)
                        return true
                    }
                    self.state = .listening(elapsedSeconds: elapsedSeconds)
                    return false
                }
            }
        }

        guard !Task.isCancelled else { return true }

        if track == nil, mayAttemptAudD {
            track = await self.attemptAudDFallback(snapshot: snapshot)
        }

        guard !Task.isCancelled else { return true }

        guard let track else {
            if isFinal {
                self.state = .noMatch
                return true
            }
            self.state = .listening(elapsedSeconds: elapsedSeconds)
            return false
        }

        // Match: stop the microphone immediately and look the song up.
        self.stopAudioEngine()
        self.state = .searchingYouTube(title: track.title, artist: track.artist)

        var song: Song?
        if let client = self.client {
            let query = "\(track.title) \(track.artist)"
            let results = try? await client.search(query, filter: .songs)
            song = results?.songs.first
            if song == nil {
                guard !Task.isCancelled else { return true }
                let allResults = try? await client.search(query, filter: .all)
                song = allResults?.songs.first ?? allResults?.videos.first
            }
        }
        guard !Task.isCancelled, case .searchingYouTube = self.state else { return true }
        self.state = .matched(recognizedTitle: track.title, recognizedArtist: track.artist, song: song)
        return true
    }

    // MARK: - Audio tap (nonisolated so the callback never inherits @MainActor)

    nonisolated private static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        captureLock: OSAllocatedUnfairLock<CaptureState>,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        let throttle = RecognitionTapThrottle()
        let maxCapturedSamples = 16_000 * 13
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            let level = VoiceSearchService.normalizedRMSLevel(from: buffer)
            // `withLockUnchecked` because this `@Sendable` tap closure
            // already owns the non-`Sendable` buffer for this callback.
            captureLock.withLockUnchecked { state in
                let downsampled = state.resampler.append(buffer: buffer)
                guard !downsampled.isEmpty else { return }
                state.samples16k.append(contentsOf: downsampled)
                let excess = state.samples16k.count - maxCapturedSamples
                if excess > 0 {
                    state.samples16k.removeFirst(excess)
                }
            }
            // Forward roughly every 3rd buffer (~15-20 Hz).
            guard throttle.shouldForward() else { return }
            onLevel(level)
        }
    }
}

/// Lock-protected counter used to throttle audio-level callbacks from the
/// real-time tap thread.
private final class RecognitionTapThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var counter = 0

    func shouldForward() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.counter += 1
        return self.counter % 3 == 0
    }
}
