import Darwin
import Foundation
import Observation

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
        var activity: [String: Any] = [
            "type": 2,
            "details": title,
            "state": artist,
            "assets": [
                "large_image": artworkURL?.absoluteString ?? "sangeet",
                "large_text": album ?? "Sangeet"
            ]
        ]
        if isPlaying && duration > 0 {
            let now = Date().timeIntervalSince1970
            let start = Int64(now - max(0, progress))
            activity["timestamps"] = [
                "start": start,
                "end": start + Int64(duration)
            ]
        }
        if !videoId.isEmpty {
            activity["buttons"] = [[
                "label": "Listen on YouTube Music",
                "url": "https://music.youtube.com/watch?v=\(videoId)"
            ]]
        }
        let object: [String: Any] = [
            "cmd": "SET_ACTIVITY",
            "args": [
                "pid": Int(pid),
                "activity": activity
            ],
            "nonce": UUID().uuidString
        ]
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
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
}

actor DiscordIPCClient {
    static let clientID = "1348660065845739570"

    private var fd: Int32 = -1
    private var nextConnectAttempt: ContinuousClock.Instant?

    var isConnected: Bool { self.fd >= 0 }

    func disconnect() {
        guard self.fd >= 0 else { return }
        Darwin.close(self.fd)
        self.fd = -1
    }

    func connectIfNeeded() -> Bool {
        if self.fd >= 0 { return true }
        if let nextConnectAttempt, ContinuousClock.now < nextConnectAttempt { return false }
        guard let socketFD = Self.openSocket() else {
            self.nextConnectAttempt = ContinuousClock.now + .seconds(30)
            return false
        }
        self.fd = socketFD
        guard Self.performHandshake(fd: socketFD) else {
            Darwin.close(socketFD)
            self.fd = -1
            self.nextConnectAttempt = ContinuousClock.now + .seconds(30)
            return false
        }
        self.nextConnectAttempt = nil
        return true
    }

    /// Sends one JSON payload framed with opcode 1 (FRAME). Returns false on any failure.
    func send(jsonPayload: Data) -> Bool {
        guard self.connectIfNeeded() else { return false }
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
        let payload = Data("{\"v\":1,\"client_id\":\"\(clientID)\"}".utf8)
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
            _ = self.settingsManager.discordRPCEnabled
            _ = self.player.currentTrack
            _ = self.player.state
            _ = self.player.progress
            _ = self.player.duration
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
        guard self.settingsManager.discordRPCEnabled,
              let track = self.player.currentTrack, self.player.isPlaying,
              !track.videoId.isEmpty, track.title != "Loading..."
        else {
            self.clearAndDisconnect()
            return
        }
        let duration = self.player.duration > 0 ? self.player.duration : (track.duration ?? 0)
        let signature = [
            track.videoId, track.title, track.artistsDisplay, track.album?.title ?? "",
            track.thumbnailURL?.absoluteString ?? "", String(Int(duration.rounded()))
        ].joined(separator: "|")
        if signature == self.lastSignature, let reportedAt = self.lastReportedAt, self.lastVideoId == track.videoId {
            let expected = self.lastReportedProgress + ContinuousClock.now.timeIntervalSince(reportedAt)
            if abs(self.player.progress - expected) <= 2 { return }
        }
        guard let payload = DiscordIPCFraming.buildActivityPayload(
            pid: self.pid,
            title: track.title,
            artist: track.artistsDisplay.isEmpty ? "Unknown Artist" : track.artistsDisplay,
            album: track.album?.title,
            artworkURL: track.thumbnailURL ?? track.fallbackThumbnailURL,
            duration: duration,
            progress: self.player.progress,
            isPlaying: true,
            videoId: track.videoId
        ) else { return }
        self.lastSignature = signature
        self.lastVideoId = track.videoId
        self.lastReportedProgress = self.player.progress
        self.lastReportedAt = .now
        Task { [weak self] in await self?.client.send(jsonPayload: payload) }
    }

    private func clearAndDisconnect() {
        let hadActivity = self.lastSignature != nil
        self.lastSignature = nil
        self.lastVideoId = nil
        self.lastReportedAt = nil
        self.lastReportedProgress = 0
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
