import Darwin
import Foundation
import Observation

struct DiscordRPCPrefs: Codable, Equatable, Sendable {
    enum LineField: String, CaseIterable, Identifiable, Codable, Sendable {
        case title
        case artist
        case album
        case nothing

        var id: String { self.rawValue }

        var displayName: String {
            switch self {
            case .title: "Song Title"
            case .artist: "Artist"
            case .album: "Album"
            case .nothing: "None"
            }
        }
    }

    enum StatusDisplay: String, CaseIterable, Identifiable, Codable, Sendable {
        case appName
        case line1
        case line2
        case both

        var id: String { self.rawValue }

        var displayName: String {
            switch self {
            case .appName: "App Name"
            case .line1: "Line 1"
            case .line2: "Line 2"
            case .both: "Line 1 + Line 2"
            }
        }

        /// Discord `status_display_type` value for this choice.
        var discordStatusDisplayType: Int {
            switch self {
            case .appName: 0
            case .line2: 1
            case .line1, .both: 2
            }
        }
    }

    var showWhenPaused: Bool = false
    var hideDetails: Bool = false
    var appName: String = ""
    var customClientID: String = ""
    var statusDisplay: StatusDisplay = .line1
    var line1: LineField = .title
    var line2: LineField = .artist
    var line3: LineField = .album
    var showArtwork: Bool = true
    var showProgress: Bool = true
    var clickableLink: Bool = true
    var showListenButton: Bool = true

    static let `default` = DiscordRPCPrefs()

    var trimmedAppName: String {
        self.appName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedCustomClientID: String {
        self.customClientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// App name shown when the custom field is empty.
    var resolvedAppName: String {
        self.trimmedAppName.isEmpty ? "Sangeet" : self.trimmedAppName
    }

    /// Discord client ID actually used for the IPC handshake.
    var effectiveClientID: String {
        self.trimmedCustomClientID.isEmpty ? DiscordIPCClient.clientID : self.trimmedCustomClientID
    }

    func resolve(_ field: LineField, title: String, artist: String, album: String?) -> String {
        switch field {
        case .title: title
        case .artist: artist
        case .album: album ?? ""
        case .nothing: ""
        }
    }

    /// Stable string representation used in the service change signature, so
    /// any settings tweak immediately pushes an updated card to Discord.
    var signature: String {
        [
            String(self.showWhenPaused), String(self.hideDetails), self.appName, self.customClientID,
            self.statusDisplay.rawValue, self.line1.rawValue, self.line2.rawValue, self.line3.rawValue,
            String(self.showArtwork), String(self.showProgress), String(self.clickableLink), String(self.showListenButton),
        ].joined(separator: "|")
    }
}

enum DiscordIPCFraming {
    nonisolated static func encode(opcode: UInt32, payload: Data) -> Data {
        var data = Data(capacity: 8 + payload.count)
        var opcodeLE = opcode.littleEndian
        var lengthLE = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &opcodeLE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &lengthLE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    nonisolated static func decodeHeader(_ data: Data) -> (opcode: UInt32, length: UInt32)? {
        guard data.count >= 8 else { return nil }
        let bytes = [UInt8](data.prefix(8))
        func littleEndian(at offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16
                | UInt32(bytes[offset + 3]) << 24
        }
        return (littleEndian(at: 0), littleEndian(at: 4))
    }

    nonisolated static func buildActivityPayload(
        pid: Int32,
        title: String,
        artist: String,
        album: String?,
        artworkURL: URL?,
        duration: TimeInterval,
        progress: TimeInterval,
        isPlaying: Bool,
        videoId: String
    ) -> Data? {
        self.activityPayload(
            title: title,
            artist: artist,
            album: album,
            artworkURL: artworkURL,
            videoId: videoId,
            elapsedSeconds: progress,
            durationSeconds: duration,
            isPlaying: isPlaying,
            pid: pid,
            prefs: .default
        )
    }

    /// Prefs-aware activity payload. Honors `hideDetails`, the line/status
    /// customization, artwork/progress/button toggles, and the paused state.
    nonisolated static func activityPayload(
        title: String,
        artist: String,
        album: String?,
        artworkURL: URL?,
        videoId: String,
        elapsedSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        isPlaying: Bool,
        pid: Int32,
        prefs: DiscordRPCPrefs,
        listenTogetherURL: String? = nil
    ) -> Data {
        let trimmedAppName = prefs.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        var activity: [String: Any] = ["type": 2]

        if prefs.hideDetails {
            activity["status_display_type"] = 0
            if !trimmedAppName.isEmpty {
                activity["name"] = trimmedAppName
            }
            return self.wrapActivity(activity, pid: pid)
        }

        activity["status_display_type"] = prefs.statusDisplay.discordStatusDisplayType
        if !trimmedAppName.isEmpty {
            activity["name"] = trimmedAppName
        }

        let resolvedLine1 = prefs.resolve(prefs.line1, title: title, artist: artist, album: album)
        let resolvedLine2 = prefs.resolve(prefs.line2, title: title, artist: artist, album: album)
        let resolvedLine3 = prefs.resolve(prefs.line3, title: title, artist: artist, album: album)

        let detailsValue: String
        let stateValue: String?
        switch prefs.statusDisplay {
        case .both:
            detailsValue = [resolvedLine1, resolvedLine2]
                .filter { !$0.isEmpty }
                .joined(separator: " — ")
            stateValue = isPlaying ? nil : "Paused"
        case .appName, .line1, .line2:
            detailsValue = resolvedLine1
            if isPlaying {
                stateValue = resolvedLine2.isEmpty ? nil : resolvedLine2
            } else {
                // Suffix the state with "Paused"; omit it entirely when there
                // is no line 2 to suffix (`small_text` still says "Paused").
                stateValue = resolvedLine2.isEmpty ? nil : "\(resolvedLine2) • Paused"
            }
        }
        if !detailsValue.isEmpty {
            activity["details"] = detailsValue
        }
        if let stateValue, !stateValue.isEmpty {
            activity["state"] = stateValue
        }

        if prefs.clickableLink, !videoId.isEmpty {
            activity["details_url"] = "https://music.youtube.com/watch?v=\(videoId)"
        }

        var assets: [String: Any] = [:]
        if prefs.showArtwork {
            let artworkString = artworkURL.flatMap { $0.absoluteString.count <= 256 ? $0.absoluteString : nil }
            assets["large_image"] = artworkString ?? "sangeet"
            assets["large_text"] = resolvedLine3.isEmpty ? "Sangeet" : resolvedLine3
        }
        if !isPlaying {
            assets["small_text"] = "Paused"
        }
        if !assets.isEmpty {
            activity["assets"] = assets
        }

        if prefs.showProgress, isPlaying, durationSeconds > 0 {
            let now = Date().timeIntervalSince1970
            let start = Int64(now - max(0, elapsedSeconds))
            activity["timestamps"] = [
                "start": start,
                "end": start + Int64(durationSeconds)
            ]
        }

        var buttons: [[String: String]] = []
        if let listenTogetherURL, !listenTogetherURL.isEmpty {
            buttons.append([
                "label": "Listen Together",
                "url": listenTogetherURL
            ])
        }
        if prefs.showListenButton, !videoId.isEmpty {
            buttons.append([
                "label": "Listen on YouTube Music",
                "url": "https://music.youtube.com/watch?v=\(videoId)"
            ])
        }
        if !buttons.isEmpty {
            activity["buttons"] = buttons
        }

        return self.wrapActivity(activity, pid: pid)
    }

    nonisolated private static func wrapActivity(_ activity: [String: Any], pid: Int32) -> Data {
        let object: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": Int(pid),
                "activity": activity
            ],
            "nonce": UUID().uuidString
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    nonisolated static func buildClearPayload(pid: Int32) -> Data? {
        let object: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": Int(pid),
                "activity": NSNull()
            ],
            "nonce": UUID().uuidString
        ]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Alias matching the shorthand name used in specs/docs.
    nonisolated static func clearPayload(pid: Int32) -> Data? {
        self.buildClearPayload(pid: pid)
    }
}

actor DiscordIPCClient {
    static let clientID = "1348660065845739570"

    private var fd: Int32 = -1
    private var nextConnectAttempt: ContinuousClock.Instant?
    private var connectedClientID: String?

    var isConnected: Bool { self.fd >= 0 }

    func disconnect() {
        if self.fd >= 0 {
            Darwin.close(self.fd)
        }
        self.fd = -1
        self.connectedClientID = nil
    }

    func connectIfNeeded(clientID: String = DiscordIPCClient.clientID) -> Bool {
        let effectiveClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Self.clientID
            : clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if self.fd >= 0 {
            if self.connectedClientID == effectiveClientID { return true }
            // Custom client ID changed: drop the old connection and reconnect
            // cleanly (immediately, without honoring the old backoff window).
            self.disconnect()
            self.nextConnectAttempt = nil
        }
        if let nextConnectAttempt, ContinuousClock.now < nextConnectAttempt { return false }
        guard let socketFD = Self.openSocket() else {
            self.nextConnectAttempt = ContinuousClock.now + .seconds(30)
            return false
        }
        self.fd = socketFD
        guard Self.performHandshake(fd: socketFD, clientID: effectiveClientID) else {
            Darwin.close(socketFD)
            self.fd = -1
            self.connectedClientID = nil
            self.nextConnectAttempt = ContinuousClock.now + .seconds(30)
            return false
        }
        self.connectedClientID = effectiveClientID
        self.nextConnectAttempt = nil
        return true
    }

    /// Sends one JSON payload framed with opcode 1 (FRAME). Returns false on any failure.
    func send(jsonPayload: Data, clientID: String = DiscordIPCClient.clientID) -> Bool {
        guard self.connectIfNeeded(clientID: clientID) else { return false }
        let framed = DiscordIPCFraming.encode(opcode: 1, payload: jsonPayload)
        guard Self.writeAll(fd: self.fd, data: framed) else {
            self.disconnect()
            self.nextConnectAttempt = ContinuousClock.now + .seconds(30)
            return false
        }
        return true
    }

    // MARK: - Socket plumbing (nonisolated helpers, all Darwin)

    nonisolated static func candidatePaths() -> [String] {
        var directories: [String] = []
        if let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpdir.isEmpty {
            directories.append(tmpdir.hasSuffix("/") ? tmpdir : tmpdir + "/")
        }
        let temporary = NSTemporaryDirectory()
        if !directories.contains(temporary) { directories.append(temporary) }
        if !directories.contains("/tmp/") { directories.append("/tmp/") }
        var paths: [String] = []
        for index in 0 ..< 10 {
            for directory in directories {
                paths.append(directory + "discord-ipc-\(index)")
            }
        }
        return paths
    }

    nonisolated static func openSocket() -> Int32? {
        for path in candidatePaths() where FileManager.default.fileExists(atPath: path) {
            guard let fd = connectTo(path: path) else { continue }
            return fd
        }
        return nil
    }

    nonisolated static func connectTo(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        // SO_NOSIGPIPE: a closed Discord socket must never kill Sangeet with SIGPIPE.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let byteCount = min(path.utf8.count, MemoryLayout.size(ofValue: address.sun_path) - 1)
        guard byteCount > 0 else {
            Darwin.close(fd)
            return nil
        }
        path.withCString { pointer in
            withUnsafeMutableBytes(of: &address.sun_path) { destination in
                destination.copyMemory(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: byteCount))
            }
        }
        let result = withUnsafeBytes(of: &address) { buffer in
            connect(fd, buffer.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(MemoryLayout<sockaddr_un>.size))
        }
        guard result == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    nonisolated static func performHandshake(fd: Int32) -> Bool {
        self.performHandshake(fd: fd, clientID: self.clientID)
    }

    nonisolated static func performHandshake(fd: Int32, clientID: String) -> Bool {
        let escapedClientID = clientID
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let payload = Data("{\"v\":1,\"client_id\":\"\(escapedClientID)\"}".utf8)
        guard writeAll(fd: fd, data: DiscordIPCFraming.encode(opcode: 0, payload: payload)) else { return false }
        // 1s poll timeout for the handshake reply, then read header + payload.
        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pollFD, 1, 1000) > 0, pollFD.revents & Int16(POLLIN) != 0 else { return false }
        guard let header = readExactly(fd: fd, count: 8),
              let decoded = DiscordIPCFraming.decodeHeader(header),
              decoded.length <= 1_048_576
        else { return false }
        if decoded.length > 0 {
            _ = readExactly(fd: fd, count: Int(decoded.length))
        }
        return true
    }

    nonisolated static func writeAll(fd: Int32, data: Data) -> Bool {
        guard fd >= 0 else { return false }
        return data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.send(fd, base.advanced(by: offset), buffer.count - offset, 0)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    nonisolated static func readExactly(fd: Int32, count: Int) -> Data? {
        guard fd >= 0, count >= 0 else { return nil }
        if count == 0 { return Data() }
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let read = data.withUnsafeMutableBytes { buffer -> Int in
                recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if read <= 0 { return nil }
            offset += read
        }
        return data
    }
}

@MainActor
final class DiscordRPCService {
    private let player: PlayerService
    private let settingsManager: SettingsManager
    private let client = DiscordIPCClient()
    private let pid = ProcessInfo.processInfo.processIdentifier

    private var observationStarted = false
    private var lastSignature: String?
    private var lastVideoId: String?
    private var lastReportedProgress: TimeInterval = 0
    private var lastReportedAt: ContinuousClock.Instant?
    private var hasSentActivity = false

    init(player: PlayerService, settingsManager: SettingsManager = .shared) {
        self.player = player
        self.settingsManager = settingsManager
    }

    func start() {
        guard !self.observationStarted else { return }
        guard !UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode else { return }
        self.observationStarted = true
        self.observe()
        self.sync()
    }

    private func observe() {
        withObservationTracking {
            if self.settingsManager.discordRPCEnabled {
                _ = self.settingsManager.discordRPCPrefs
                _ = self.player.currentTrack
                _ = self.player.state
                _ = self.player.progress
                _ = self.player.duration
                _ = ListenTogetherService.shared.roomCode
                _ = ListenTogetherService.shared.phase
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sync()
                self.observe()
            }
        }
    }

    private func sync() {
        guard !UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode else { return }
        let prefs = self.settingsManager.discordRPCPrefs
        let isPlaying = self.player.isPlaying
        // Paused (not stopped/nil): a track is loaded but playback is paused.
        let isPaused = self.player.state == .paused && self.player.currentTrack != nil
        guard self.settingsManager.discordRPCEnabled,
              let track = self.player.currentTrack,
              isPlaying || (prefs.showWhenPaused && isPaused),
              !track.videoId.isEmpty, track.title != "Loading..."
        else {
            self.clearAndDisconnect()
            return
        }
        let duration = self.player.duration > 0 ? self.player.duration : (track.duration ?? 0)
        let listenTogetherURL = ListenTogetherService.shared.isActive ? ListenTogetherService.shared.shareURL : nil
        let signature = [
            track.videoId, track.title, track.artistsDisplay, track.album?.title ?? "",
            track.thumbnailURL?.absoluteString ?? "", String(Int(duration.rounded())),
            isPlaying ? "playing" : "paused", prefs.signature, listenTogetherURL ?? ""
        ].joined(separator: "|")
        if signature == self.lastSignature, let reportedAt = self.lastReportedAt, self.lastVideoId == track.videoId {
            if !isPlaying { return }
            let expected = self.lastReportedProgress + ContinuousClock.now.timeIntervalSince(reportedAt)
            if abs(self.player.progress - expected) <= 2 { return }
        }
        let payload = DiscordIPCFraming.activityPayload(
            title: track.title,
            artist: track.artistsDisplay.isEmpty ? "Unknown Artist" : track.artistsDisplay,
            album: track.album?.title,
            artworkURL: track.thumbnailURL ?? track.fallbackThumbnailURL,
            videoId: track.videoId,
            elapsedSeconds: self.player.progress,
            durationSeconds: duration,
            isPlaying: isPlaying,
            pid: self.pid,
            prefs: prefs,
            listenTogetherURL: listenTogetherURL
        )
        self.lastSignature = signature
        self.lastVideoId = track.videoId
        self.lastReportedProgress = self.player.progress
        self.lastReportedAt = .now
        self.hasSentActivity = true
        let effectiveClientID = prefs.effectiveClientID
        Task { [weak self] in await self?.client.send(jsonPayload: payload, clientID: effectiveClientID) }
    }

    private func clearAndDisconnect() {
        let hadActivity = self.lastSignature != nil
        self.lastSignature = nil
        self.lastVideoId = nil
        self.lastReportedAt = nil
        self.lastReportedProgress = 0
        guard self.hasSentActivity else { return }
        self.hasSentActivity = false
        guard hadActivity, let payload = DiscordIPCFraming.buildClearPayload(pid: self.pid) else {
            Task { [weak self] in await self?.client.disconnect() }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.client.send(jsonPayload: payload)
            await self.client.disconnect()
        }
    }
}

private extension ContinuousClock.Instant {
    func timeIntervalSince(_ other: ContinuousClock.Instant) -> TimeInterval {
        let duration = self - other
        return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
