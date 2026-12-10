import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class VoiceSearchService {
    enum State: Equatable {
        case idle
        case requestingPermission
        case listening(transcript: String)
        case finished(transcript: String)
        case noSpeech
        case error(String)
    }

    private(set) var state: State = .idle
    private(set) var inputLevel: Float = 0

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var noSpeechTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var silenceCommitTask: Task<Void, Never>?

    /// Tears down any prior session, checks/requests speech + microphone
    /// authorization, then starts listening.
    func startListening(locale: Locale = .autoupdatingCurrent) {
        self.tearDownSession()

        var speechStatus = SFSpeechRecognizer.authorizationStatus()
        var microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        let needsSpeechRequest = speechStatus == .notDetermined
        let needsMicrophoneRequest = microphoneStatus == .notDetermined

        guard needsSpeechRequest || needsMicrophoneRequest else {
            // Both already determined: fail fast on denial, otherwise listen.
            if speechStatus != .authorized {
                self.state = .error(Self.speechDeniedMessage)
                return
            }
            if microphoneStatus != .authorized {
                self.state = .error(Self.microphoneDeniedMessage)
                return
            }
            self.beginListening(locale: locale)
            return
        }

        self.state = .requestingPermission
        self.permissionTask = Task { @MainActor [weak self] in
            if needsSpeechRequest {
                speechStatus = await Self.requestSpeechAuthorization()
            }
            guard let self, !Task.isCancelled else { return }
            if speechStatus != .authorized {
                self.state = .error(Self.speechDeniedMessage)
                return
            }

            if needsMicrophoneRequest {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                microphoneStatus = granted ? .authorized : .denied
            }
            guard !Task.isCancelled else { return }
            if microphoneStatus != .authorized {
                self.state = .error(Self.microphoneDeniedMessage)
                return
            }

            self.beginListening(locale: locale)
        }
    }

    func commitCurrentTranscript() {
        guard case let .listening(transcript) = self.state else { return }
        let trimmed = Self.cleanedTranscript(transcript)
        guard !trimmed.isEmpty else { return }
        self.tearDownSession()
        self.state = .finished(transcript: trimmed)
    }

    func stop() {
        self.tearDownSession()
        self.state = .idle
    }

    // MARK: - Private

    private static let speechDeniedMessage =
        "Speech recognition access is required for voice search. Enable Sangeet in System Settings → Privacy & Security → Speech Recognition."
    private static let microphoneDeniedMessage =
        "Microphone access is required for voice search. Enable Sangeet in System Settings → Privacy & Security → Microphone."

    private func tearDownSession() {
        self.permissionTask?.cancel()
        self.permissionTask = nil
        self.noSpeechTimeoutTask?.cancel()
        self.noSpeechTimeoutTask = nil
        self.silenceCommitTask?.cancel()
        self.silenceCommitTask = nil

        if let audioEngine = self.audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        self.audioEngine = nil

        self.recognitionRequest?.endAudio()
        self.recognitionRequest = nil
        self.recognitionTask?.cancel()
        self.recognitionTask = nil
        self.recognizer = nil

        self.inputLevel = 0
    }

    private func beginListening(locale: Locale) {
        guard let recognizer = SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
            recognizer.isAvailable
        else {
            self.state = .error("Speech recognition is currently unavailable.")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = false
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            self.state = .error("No microphone input device is available.")
            return
        }

        Self.installAudioTap(on: inputNode, format: format, request: request) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, case .listening = self.state else { return }
                self.inputLevel = level
            }
        }

        let task = Self.startRecognitionTask(recognizer: recognizer, request: request) { [weak self] transcript, isFinal, errorDescription in
            Task { @MainActor [weak self] in
                self?.handleRecognitionUpdate(
                    transcript: transcript,
                    isFinal: isFinal,
                    errorDescription: errorDescription
                )
            }
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            request.endAudio()
            task.cancel()
            self.state = .error("Could not start the microphone: \(error.localizedDescription)")
            return
        }

        self.recognizer = recognizer
        self.audioEngine = engine
        self.recognitionRequest = request
        self.recognitionTask = task
        self.state = .listening(transcript: "")

        self.noSpeechTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.state == .listening(transcript: "") else { return }
            self.tearDownSession()
            self.state = .noSpeech
        }
    }

    private func handleRecognitionUpdate(transcript: String, isFinal: Bool, errorDescription: String?) {
        guard case let .listening(currentTranscript) = self.state else { return }

        let cleaned = Self.cleanedTranscript(transcript)

        if let errorDescription {
            if !cleaned.isEmpty {
                self.state = .listening(transcript: cleaned)
                self.commitCurrentTranscript()
            } else if !currentTranscript.isEmpty {
                self.commitCurrentTranscript()
            } else {
                self.tearDownSession()
                self.state = .error(errorDescription.isEmpty ? "Speech recognition failed." : errorDescription)
            }
            return
        }

        guard !cleaned.isEmpty else { return }

        self.noSpeechTimeoutTask?.cancel()
        self.noSpeechTimeoutTask = nil
        self.state = .listening(transcript: cleaned)

        if isFinal {
            self.commitCurrentTranscript()
            return
        }

        self.silenceCommitTask?.cancel()
        self.silenceCommitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard let self, !Task.isCancelled else { return }
            self.commitCurrentTranscript()
        }
    }

    // MARK: - Nonisolated helpers (callbacks must not inherit @MainActor)

    /// Installed from a `nonisolated` helper so the CoreAudio tap closure does
    /// not inherit `@MainActor` isolation and trip Swift 6 runtime checks on
    /// the real-time audio thread.
    nonisolated static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        let throttle = TapThrottle()
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            request.append(buffer)
            // Forward roughly every 2nd buffer (~20+ Hz) to avoid spamming
            // the main actor on every audio callback.
            guard throttle.shouldForward() else { return }
            onLevel(Self.normalizedRMSLevel(from: buffer))
        }
    }

    /// Created from a `nonisolated` helper so the recognizer's background
    /// callback closure does not inherit `@MainActor` isolation.
    nonisolated static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onUpdate: @escaping @Sendable (String, Bool, String?) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcript = result.map { Self.cleanedTranscript($0.bestTranscription.formattedString) } ?? ""
            let isFinal = result?.isFinal ?? false
            onUpdate(transcript, isFinal, error?.localizedDescription)
        }
    }

    nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - Pure helpers (unit-testable)

    nonisolated static func normalizedRMSLevel(samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumOfSquares: Float = 0
        for sample in samples {
            sumOfSquares += sample * sample
        }
        let rms = (sumOfSquares / Float(samples.count)).squareRoot()
        return min(max(rms * 6.0, 0), 1)
    }

    nonisolated static func normalizedRMSLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard buffer.frameLength > 0, let channelData = buffer.floatChannelData else { return 0 }
        let channel = channelData[0]
        let stride = buffer.stride
        var sumOfSquares: Float = 0
        for index in 0..<Int(buffer.frameLength) {
            let sample = channel[index * stride]
            sumOfSquares += sample * sample
        }
        let rms = (sumOfSquares / Float(buffer.frameLength)).squareRoot()
        return min(max(rms * 6.0, 0), 1)
    }

    nonisolated static func cleanedTranscript(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// Lock-protected counter used to throttle audio-level callbacks from the
/// real-time tap thread.
private final class TapThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var counter = 0

    func shouldForward() -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.counter += 1
        return self.counter % 2 == 0
    }
}
