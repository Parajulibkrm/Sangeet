import AVFoundation
import Foundation
import Observation
import ShazamKit

/// Nonisolated bridge for `SHSessionDelegate` callbacks.
///
/// ShazamKit may invoke its delegate off the main actor, so this forwarder
/// stays off `@MainActor` and hops to the main actor before touching the
/// (main-actor-isolated) `SongRecognitionService`. This avoids Swift 6
/// isolation assertions when a background callback fires.
private final class ShazamSessionForwarder: NSObject, SHSessionDelegate, @unchecked Sendable {
    private let onMatch: @MainActor (String, String) -> Void

    init(onMatch: @escaping @MainActor (String, String) -> Void) {
        self.onMatch = onMatch
    }

    func session(_ session: SHSession, didFind match: SHMatch) {
        guard let item = match.mediaItems.first,
              let title = item.title, !title.isEmpty,
              let artist = item.artist, !artist.isEmpty
        else { return }
        let onMatch = self.onMatch
        Task { @MainActor in
            onMatch(title, artist)
        }
    }

    func session(_ session: SHSession, didNotFindMatchFor signature: SHSignature, error: Error?) {
        // Streaming matching produces multiple attempts; keep listening
        // until a match arrives or the 12-second timeout fires.
    }
}

@MainActor
@Observable
final class SongRecognitionService {
    enum State: Equatable {
        case idle
        case requestingPermission
        case listening
        case searchingYouTube(title: String, artist: String)
        case matched(recognizedTitle: String, recognizedArtist: String, song: Song?)
        case noMatch
        case error(String)
    }

    private(set) var state: State = .idle

    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private var shSession: SHSession?
    @ObservationIgnored private var sessionForwarder: ShazamSessionForwarder?
    @ObservationIgnored private var client: (any YTMusicClientProtocol)?
    @ObservationIgnored private var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    /// Checks/requests microphone permission, then starts listening.
    /// Safe to call again (e.g. "Try Again") from any state: any previous
    /// listening session or in-flight search is torn down first.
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

    /// Stops the audio engine, removes the tap, and cancels any in-flight
    /// permission/timeout/search work, returning to `.idle`.
    func stop() {
        self.tearDownActivity()
        self.state = .idle
    }

    // MARK: - Private

    private static let microphoneDeniedMessage =
        "Microphone access is required to identify songs. Enable Sangeet in System Settings → Privacy & Security → Microphone."

    private func tearDownActivity() {
        self.permissionTask?.cancel()
        self.permissionTask = nil
        self.timeoutTask?.cancel()
        self.timeoutTask = nil
        self.searchTask?.cancel()
        self.searchTask = nil
        self.stopAudioEngine()
    }

    private func stopAudioEngine() {
        if let audioEngine = self.audioEngine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        self.audioEngine = nil
        self.shSession?.delegate = nil
        self.shSession = nil
        self.sessionForwarder = nil
    }

    private func beginListening() {
        let engine = AVAudioEngine()
        let session = SHSession()
        let forwarder = ShazamSessionForwarder { [weak self] title, artist in
            self?.handleMatch(title: title, artist: artist)
        }
        session.delegate = forwarder

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            session.delegate = nil
            self.state = .error("No audio input device is available.")
            return
        }
        Self.installAudioTap(on: inputNode, format: format, session: session)

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            session.delegate = nil
            self.state = .error("Could not start the microphone: \(error.localizedDescription)")
            return
        }

        self.audioEngine = engine
        self.shSession = session
        self.sessionForwarder = forwarder
        self.state = .listening

        self.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, self.state == .listening else { return }
            self.stopAudioEngine()
            self.state = .noMatch
        }
    }

    private func handleMatch(title: String, artist: String) {
        guard self.state == .listening else { return }
        self.stopAudioEngine()
        self.timeoutTask?.cancel()
        self.timeoutTask = nil

        self.state = .searchingYouTube(title: title, artist: artist)

        guard let client = self.client else {
            self.state = .matched(recognizedTitle: title, recognizedArtist: artist, song: nil)
            return
        }

        self.searchTask = Task { @MainActor [weak self] in
            let topSong = try? await client.search("\(title) \(artist)", filter: .songs)
            guard let self, !Task.isCancelled,
                  case .searchingYouTube = self.state
            else { return }
            let song = topSong?.songs.first ?? topSong?.videos.first
            self.state = .matched(recognizedTitle: title, recognizedArtist: artist, song: song)
        }
    }

    /// Installed from a `nonisolated` helper so the CoreAudio tap closure does
    /// not inherit `@MainActor` isolation and trip Swift 6 runtime checks on
    /// the real-time audio thread.
    private nonisolated static func installAudioTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        session: SHSession
    ) {
        inputNode.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, time in
            session.matchStreamingBuffer(buffer, at: time)
        }
    }
}
