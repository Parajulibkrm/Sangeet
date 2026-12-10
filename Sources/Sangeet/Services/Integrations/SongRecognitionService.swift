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

        let signature = await Task.detached(priority: .userInitiated) {
            AcousticSignature.fromSamples(snapshot)
        }.value
        guard !Task.isCancelled else { return true }

        guard signature.peakCount > 0 else {
            if isFinal {
                self.state = .noMatch
                return true
            }
            self.state = .listening(elapsedSeconds: elapsedSeconds)
            return false
        }

        let track: RecognizedTrack?
        do {
            track = try await ShazamDiscoveryClient.identify(signature: signature)
        } catch let error as ShazamDiscoveryError {
            switch error {
            case let .rateLimited(retryAfterSeconds):
                self.stopAudioEngine()
                self.state = .error(
                    "Song recognition is temporarily busy. Please try again in \(retryAfterSeconds) seconds."
                )
                return true
            case let .networkError(message):
                Self.logger.error("Discovery request failed: \(message, privacy: .public)")
                if isFinal {
                    self.state = .error(message)
                    return true
                }
                self.state = .listening(elapsedSeconds: elapsedSeconds)
                return false
            }
        } catch {
            Self.logger.error("Discovery request failed: \(error.localizedDescription, privacy: .public)")
            if isFinal {
                self.state = .error(error.localizedDescription)
                return true
            }
            self.state = .listening(elapsedSeconds: elapsedSeconds)
            return false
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
            let results = try? await client.search("\(track.title) \(track.artist)", filter: .songs)
            song = results?.songs.first ?? results?.videos.first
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
