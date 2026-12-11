import AVFoundation
import Foundation
import Observation
import ShazamKit
import UserNotifications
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

    private static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }()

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

        let urlSession = session ?? Self.defaultSession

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

/// One-shot bridge from the `SHSessionDelegate` callback API to async/await.
///
/// Deliberately NOT `@MainActor`: ShazamKit may invoke delegate callbacks on
/// a background queue, and a MainActor-isolated delegate would trip Swift 6
/// isolation assertions. The continuation is resumed exactly once — the
/// first of {match, no-match/error, timeout} wins under a lock — so a late
/// delegate callback after a timeout can never double-resume it.
private final class ShazamKitMatchBridge: NSObject, SHSessionDelegate, @unchecked Sendable {
    enum ShazamKitOutcome: Sendable {
        case matched(RecognizedTrack)
        case noMatch
        case unavailable
    }

    private static let logger = Logger(subsystem: "com.sertacozercan.Kaset", category: "SongRecognition.ShazamKit")

    private let lock = NSLock()
    private var continuation: CheckedContinuation<ShazamKitOutcome, Never>?
    private var session: SHSession?
    private var didLogUnavailable = false

    static func match(signature: SHSignature, timeoutSeconds: Double = 6.0) async -> ShazamKitOutcome {
        let bridge = ShazamKitMatchBridge()
        return await withCheckedContinuation { continuation in
            bridge.begin(signature: signature, continuation: continuation, timeoutSeconds: timeoutSeconds)
        }
    }

    private func begin(
        signature: SHSignature,
        continuation: CheckedContinuation<ShazamKitOutcome, Never>,
        timeoutSeconds: Double
    ) {
        self.lock.lock()
        self.continuation = continuation
        let session = SHSession()
        session.delegate = self
        self.session = session
        self.lock.unlock()

        // The timeout task strongly retains the bridge (and therefore the
        // session) until it fires, so neither can be released mid-match.
        // After a delegate-driven resume `session`/`continuation` are nilled
        // out, so the late timeout resume below is a harmless no-op.
        Task { [self] in
            let nanoseconds = UInt64(max(0, timeoutSeconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            self.resume(with: .noMatch)
        }

        session.match(signature)
    }

    /// Resumes the continuation if it is still pending; later calls no-op.
    private func resume(with outcome: ShazamKitOutcome) {
        self.lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.session = nil
        self.lock.unlock()
        continuation?.resume(returning: outcome)
    }

    // MARK: - SHSessionDelegate (nonisolated; may arrive on any queue)

    func session(_ session: SHSession, didFind match: SHMatch) {
        for item in match.mediaItems {
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { continue }
            self.resume(with: .matched(RecognizedTrack(title: title, artist: item.artist ?? "")))
            return
        }
        self.resume(with: .noMatch)
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        if let error {
            // SHErrorCodeMatchAttemptFailed (202) is how ShazamKit reports a
            // catalog access failure — e.g. the ShazamKit entitlement is
            // missing from the provisioning profile. Log once and let the
            // caller fall through to the next recognition tier.
            let nsError = error as NSError
            if nsError.domain == SHErrorDomain,
               nsError.code == SHError.Code.matchAttemptFailed.rawValue
            {
                self.lock.lock()
                let shouldLog = !self.didLogUnavailable
                self.didLogUnavailable = true
                self.lock.unlock()
                if shouldLog {
                    Self.logger.info(
                        "ShazamKit catalog match failed (code 202); treating ShazamKit as unavailable for this session."
                    )
                }
                self.resume(with: .unavailable)
                return
            }
        }
        self.resume(with: .noMatch)
    }
}

@MainActor
@Observable
final class SongRecognitionService {
    static let shared = SongRecognitionService()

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

    enum CaptureSource: String, CaseIterable, Identifiable, Codable, Sendable {
        case microphone
        case systemAudio

        var id: String { self.rawValue }

        var displayName: String {
            switch self {
            case .microphone: "Mic"
            case .systemAudio: "Mac Audio"
            }
        }

        var longDisplayName: String {
            switch self {
            case .microphone: "Microphone"
            case .systemAudio: "Mac Audio"
            }
        }

        var symbolName: String {
            switch self {
            case .microphone: "mic.fill"
            case .systemAudio: "speaker.wave.2.fill"
            }
        }
    }

    enum MatchEngine: String, Equatable, Sendable {
        case shazamKit = "Shazam"
        case shazamDiscovery = "Shazam (vDSP)"
        case audd = "AudD"
    }

    private(set) var state: State = .idle {
        didSet {
            guard oldValue != self.state, self.isHeadlessSession else { return }
            switch self.state {
            case .noMatch:
                self.postHeadlessNotification(
                    title: "No Song Found",
                    body: "Sangeet couldn't identify a song from the audio it heard."
                )
            case let .error(message):
                self.postHeadlessNotification(title: "Song Recognition Failed", body: message)
            default:
                break
            }
        }
    }

    private(set) var inputLevel: Float = 0 {
        didSet {
            var history = self.levelHistory
            if history.count >= 5 {
                history.removeFirst(history.count - 4)
            }
            while history.count < 4 {
                history.append(0)
            }
            history.append(self.inputLevel)
            self.levelHistory = history
        }
    }

    private(set) var activeSource: CaptureSource = .microphone
    private(set) var lastMatchEngine: MatchEngine?
    private(set) var levelHistory: [Float] = [0, 0, 0, 0, 0]
    private(set) var isPermissionError: Bool = false
    private(set) var isHeadlessSession: Bool = false

    var isActive: Bool {
        switch self.state {
        case .requestingPermission, .listening, .identifying, .searchingYouTube:
            true
        case .idle, .matched, .noMatch, .error:
            false
        }
    }

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognitionTask: Task<Void, Never>?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var client: (any YTMusicClientProtocol)?
    @ObservationIgnored private var didAttemptAudDFallback = false
    @ObservationIgnored private var shazamKitUnavailableForSession = false
    @ObservationIgnored private var systemAudioCapture: SystemAudioCapture?
    @ObservationIgnored private var shouldAutoPlay = false
    @ObservationIgnored private var playerService: PlayerService?

    /// `embedded.provisionprofile` lives directly inside `Contents/`, not
    /// `Contents/Resources/`. Tier 1 (Apple ShazamKit) is only attempted when
    /// a profile was embedded at build time — skipping it entirely otherwise
    /// avoids a guaranteed-unauthorized catalog round-trip.
    private nonisolated static var hasEmbeddedProvisioningProfile: Bool {
        FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path
        )
    }

    /// Builds an `SHSignature` from peak-normalized 16 kHz mono samples.
    ///
    /// A fresh `SHSignatureGenerator` is created inside the caller-provided
    /// (detached) context from a plain `[Float]` snapshot: `SHSignatureGenerator`
    /// is not `Sendable`, so it is never stored in the audio capture state or
    /// touched on the real-time audio thread. ShazamKit explicitly supports
    /// 16 kHz mono Float32 PCM. Samples are clamped to the last 11 seconds so
    /// the signature never exceeds the catalog's maximum query duration.
    nonisolated static func makeShazamKitSignature(fromSamples16k samples: [Float]) -> SHSignature? {
        guard !samples.isEmpty else { return nil }
        let clamped = Array(samples.suffix(16_000 * 11))
        guard !clamped.isEmpty,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: 16_000,
                  channels: 1,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clamped.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(clamped.count)
        for index in clamped.indices {
            channel[index] = clamped[index]
        }

        let generator = SHSignatureGenerator()
        do {
            try generator.append(buffer, at: nil)
        } catch {
            return nil
        }
        let signature = generator.signature()
        guard signature.duration > 0 else { return nil }
        return signature
    }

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

    func startListening(
        client: any YTMusicClientProtocol,
        source: CaptureSource? = nil,
        autoPlay: Bool? = nil,
        headless: Bool = false,
        playerService: PlayerService? = nil
    ) {
        self.tearDownActivity()
        self.shazamKitUnavailableForSession = false
        self.client = client

        let chosenSource = source ?? SettingsManager.shared.recognitionAudioSource
        self.activeSource = chosenSource
        self.isHeadlessSession = headless
        self.lastMatchEngine = nil
        self.isPermissionError = false
        self.shouldAutoPlay = autoPlay ?? SettingsManager.shared.recognitionAutoPlay
        self.playerService = playerService ?? PlayerService.shared

        if chosenSource == .systemAudio {
            self.beginSystemAudioListening()
            return
        }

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
                    self.isPermissionError = true
                    self.state = .error(Self.microphoneDeniedMessage)
                }
            }
        case .denied, .restricted:
            self.isPermissionError = true
            self.state = .error(Self.microphoneDeniedMessage)
        @unknown default:
            self.isPermissionError = true
            self.state = .error(Self.microphoneDeniedMessage)
        }
    }

    func stop() {
        self.tearDownActivity()
        self.client = nil
        self.playerService = nil
        self.state = .idle
    }

    // MARK: - Private

    private func tearDownActivity() {
        self.permissionTask?.cancel()
        self.permissionTask = nil
        self.recognitionTask?.cancel()
        self.recognitionTask = nil
        self.captureLock.withLock { $0 = CaptureState() }
        self.stopAudioEngine()
        self.inputLevel = 0
        self.levelHistory = [0, 0, 0, 0, 0]
        self.didAttemptAudDFallback = false
        self.shazamKitUnavailableForSession = false
    }

    private func stopAudioEngine() {
        if let audioEngine = self.audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        self.audioEngine = nil
        self.systemAudioCapture?.stop()
        self.systemAudioCapture = nil
        self.inputLevel = 0
        self.levelHistory = [0, 0, 0, 0, 0]
    }

    private func postHeadlessNotification(title: String, body: String) {
        guard self.isHeadlessSession else { return }
        guard Bundle.main.bundleIdentifier != nil && !UITestConfig.isRunningUnitTests else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = nil
        let request = UNNotificationRequest(
            identifier: "song-recognition-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    private func beginRecognitionLoop() {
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

    private func beginSystemAudioListening() {
        if let player = self.playerService, player.isPlaying {
            Task { await player.pause() }
        }

        self.captureLock.withLock { $0 = CaptureState() }
        self.didAttemptAudDFallback = false
        self.shazamKitUnavailableForSession = false

        let capture = SystemAudioCapture()
        self.systemAudioCapture = capture
        self.state = .listening(elapsedSeconds: 0)

        let captureLock = self.captureLock
        let throttle = RecognitionTapThrottle()
        let maxCapturedSamples = 16_000 * 13
        do {
            try capture.start(onSamples: { [weak self] monoSamples, sampleRate in
                var level: Float = 0
                if !monoSamples.isEmpty {
                    var sum: Float = 0
                    for sample in monoSamples where sample.isFinite {
                        sum += sample * sample
                    }
                    level = sqrt(sum / Float(monoSamples.count))
                    level = min(1, level * 2)
                }
                captureLock.withLockUnchecked { state in
                    let downsampled = state.resampler.append(monoSamples: monoSamples, inputSampleRate: sampleRate)
                    guard !downsampled.isEmpty else { return }
                    state.samples16k.append(contentsOf: downsampled)
                    let excess = state.samples16k.count - maxCapturedSamples
                    if excess > 0 {
                        state.samples16k.removeFirst(excess)
                    }
                }
                guard throttle.shouldForward() else { return }
                Task { @MainActor [weak self] in
                    guard let self, case .listening = self.state else { return }
                    self.inputLevel = level
                }
            })
        } catch let error as SystemAudioCapture.CaptureError {
            self.systemAudioCapture = nil
            switch error {
            case .permissionDenied:
                self.isPermissionError = true
                self.state = .error(error.localizedDescription)
            case .unsupported:
                self.state = .error(error.localizedDescription)
            case .setupFailed:
                self.state = .error(error.localizedDescription)
            }
            return
        } catch {
            self.systemAudioCapture = nil
            self.state = .error(error.localizedDescription)
            return
        }

        self.beginRecognitionLoop()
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
        self.shazamKitUnavailableForSession = false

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
        self.beginRecognitionLoop()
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
            } else {
                self.lastMatchEngine = .audd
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

        let mayAttemptAudD = self.shouldAttemptAudDFallback(
            isFinal: isFinal,
            elapsedSeconds: elapsedSeconds,
            snapshotCount: snapshot.count
        )

        var track: RecognizedTrack?

        // Tier 1 — Apple ShazamKit. Only attempted when a provisioning
        // profile was embedded at build time (Contents/embedded.provisionprofile)
        // and ShazamKit has not already proven unavailable this session. The
        // signature is built from the normalized snapshot in a detached task,
        // so no non-Sendable SHSignatureGenerator is ever stored or touched
        // on the audio thread.
        if !self.shazamKitUnavailableForSession, Self.hasEmbeddedProvisioningProfile {
            let shazamSignature = await Task.detached(priority: .userInitiated) {
                Self.makeShazamKitSignature(fromSamples16k: normalizedSnapshot)
            }.value
            guard !Task.isCancelled else { return true }
            if let shazamSignature {
                switch await ShazamKitMatchBridge.match(signature: shazamSignature) {
                case let .matched(matchedTrack):
                    track = matchedTrack
                    self.lastMatchEngine = .shazamKit
                case .unavailable:
                    self.shazamKitUnavailableForSession = true
                case .noMatch:
                    break
                }
                guard !Task.isCancelled else { return true }
            }
        }

        // Tier 2 — pure-Swift vDSP Shazam discovery signature.
        let signature: AcousticSignature?
        if track == nil {
            signature = await Task.detached(priority: .userInitiated) {
                AcousticSignature.fromSamples(normalizedSnapshot)
            }.value
        } else {
            signature = nil
        }
        guard !Task.isCancelled else { return true }

        if let signature, signature.peakCount > 0 {
            do {
                track = try await ShazamDiscoveryClient.identify(signature: signature)
                if track != nil {
                    self.lastMatchEngine = .shazamDiscovery
                }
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

        // Tier 3 — AudD cloud WAV fallback (8s / 12s attempts only).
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
        if self.isHeadlessSession {
            SongRecognitionHistory.shared.record(title: track.title, artist: track.artist, song: song)
        }
        self.state = .matched(recognizedTitle: track.title, recognizedArtist: track.artist, song: song)
        if self.shouldAutoPlay, let song, let player = self.playerService {
            let intent = player.beginMusicPlaybackIntent()
            Task { await player.playWithRadio(song: song, intent: intent) }
        }
        if self.isHeadlessSession {
            self.postHeadlessNotification(
                title: self.shouldAutoPlay && song != nil ? "Playing Identified Song" : "Song Identified",
                body: track.artist.isEmpty ? track.title : "\(track.title) — \(track.artist)"
            )
        }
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
