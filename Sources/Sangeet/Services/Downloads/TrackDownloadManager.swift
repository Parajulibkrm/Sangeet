import Foundation
import Observation

struct DownloadedTrack: Codable, Identifiable, Equatable, Sendable {
    var id: String { self.song.videoId }
    let song: Song
    let fileName: String
    let fileSizeBytes: Int64
    let downloadedAt: Date
    let bitrateKbps: Int?
    let codecLabel: String?
    let loudnessDB: Float?
}

enum DownloadState: Equatable, Sendable {
    case queued
    case downloading(progress: Double)
    case failed(String)
}

/// Persistent offline downloads (Application Support). At most two run at
/// once; bytes stream to a temp file in 64 KiB chunks so RAM stays small.
/// A track already in `LocalTrackCache` is copied over with no network use.
@MainActor
@Observable
final class TrackDownloadManager {
    static let shared = TrackDownloadManager()

    private enum DownloadFailure: Error, LocalizedError {
        case hlsOnly
        case empty
        case missingSource

        var errorDescription: String? {
            switch self {
            case .hlsOnly: "HLS-only stream cannot be saved offline"
            case .empty: "Downloaded file was empty"
            case .missingSource: "Downloaded file is missing"
            }
        }
    }

    private(set) var tracks: [DownloadedTrack] = []
    private(set) var activeDownloads: [String: DownloadState] = [:]

    var totalDiskBytes: Int64 {
        self.tracks.reduce(0) { $0 + $1.fileSizeBytes }
    }

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var queuedSongs: [Song] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    init(
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Sangeet/Downloads", isDirectory: true)
    ) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.tracks = Self.loadIndex(from: directory.appendingPathComponent("index.json"))
            .sorted { $0.downloadedAt > $1.downloadedAt }
    }

    // MARK: - Lookup

    func isDownloaded(_ videoId: String) -> Bool {
        self.tracks.contains { $0.song.videoId == videoId }
    }

    func downloadedTrack(for videoId: String) -> DownloadedTrack? {
        self.tracks.first { $0.song.videoId == videoId }
    }

    func localFileURL(for videoId: String) -> URL? {
        guard let track = self.downloadedTrack(for: videoId) else { return nil }
        let url = self.directory.appendingPathComponent(track.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    // MARK: - Download control

    func download(_ song: Song) {
        let videoId = song.videoId
        guard !self.isDownloaded(videoId) else { return }
        if let state = self.activeDownloads[videoId] {
            switch state {
            case .queued, .downloading: return
            case .failed: break
            }
        }
        guard !self.queuedSongs.contains(where: { $0.videoId == videoId }) else { return }
        self.queuedSongs.append(song)
        self.activeDownloads[videoId] = .queued
        self.startNextDownloads()
    }

    func downloadAll(_ songs: [Song]) {
        for song in songs {
            self.download(song)
        }
    }

    func cancelDownload(videoId: String) {
        let wasQueued = self.queuedSongs.contains { $0.videoId == videoId }
        self.queuedSongs.removeAll { $0.videoId == videoId }
        if let task = self.tasks[videoId] {
            task.cancel()
            self.activeDownloads[videoId] = nil
        } else if wasQueued {
            self.activeDownloads[videoId] = nil
        }
    }

    func removeDownload(videoId: String) {
        self.tasks[videoId]?.cancel()
        self.tasks[videoId] = nil
        self.queuedSongs.removeAll { $0.videoId == videoId }
        self.activeDownloads[videoId] = nil
        if let track = self.downloadedTrack(for: videoId) {
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(track.fileName))
        }
        self.tracks.removeAll { $0.song.videoId == videoId }
        self.saveIndex()
    }

    func clearAllDownloads() {
        for task in self.tasks.values { task.cancel() }
        self.tasks.removeAll()
        self.queuedSongs.removeAll()
        self.activeDownloads.removeAll()
        for track in self.tracks {
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(track.fileName))
        }
        if let files = try? FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil) {
            for file in files where file.lastPathComponent.contains(".part-") {
                try? FileManager.default.removeItem(at: file)
            }
        }
        self.tracks.removeAll()
        self.saveIndex()
    }

    // MARK: - Registration (worker + tests)

    @discardableResult
    func registerDownloadedFile(
        song: Song,
        from tempURL: URL,
        bitrateKbps: Int?,
        codecLabel: String?,
        loudnessDB: Float?
    ) throws -> DownloadedTrack {
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: tempURL.path) else {
            throw DownloadFailure.missingSource
        }
        let fileName = "\(Self.sanitized(song.videoId)).m4a"
        let destination = self.directory.appendingPathComponent(fileName)
        if destination.standardizedFileURL != tempURL.standardizedFileURL {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            do {
                try FileManager.default.moveItem(at: tempURL, to: destination)
            } catch {
                try FileManager.default.copyItem(at: tempURL, to: destination)
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        let values = try? destination.resourceValues(forKeys: [.fileSizeKey])
        let track = DownloadedTrack(
            song: song,
            fileName: fileName,
            fileSizeBytes: Int64(values?.fileSize ?? 0),
            downloadedAt: Date(),
            bitrateKbps: bitrateKbps,
            codecLabel: codecLabel,
            loudnessDB: loudnessDB
        )
        self.tracks.removeAll { $0.song.videoId == song.videoId }
        self.tracks.insert(track, at: 0)
        self.tracks.sort { $0.downloadedAt > $1.downloadedAt }
        self.saveIndex()
        self.warmArtwork(for: song)
        return track
    }

    // MARK: - Worker pool (max 2 concurrent)

    private func startNextDownloads() {
        while self.tasks.count < 2, !self.queuedSongs.isEmpty {
            let song = self.queuedSongs.removeFirst()
            let videoId = song.videoId
            if self.isDownloaded(videoId) {
                self.activeDownloads[videoId] = nil
                continue
            }
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.performDownload(song: song)
            }
            self.tasks[videoId] = task
        }
    }

    private func finishDownload(videoId: String, keepFailure: Bool = false) {
        self.tasks[videoId] = nil
        if !keepFailure {
            self.activeDownloads[videoId] = nil
        }
        self.startNextDownloads()
    }

    private func performDownload(song: Song) async {
        let videoId = song.videoId
        let tempURL = self.directory.appendingPathComponent(".\(Self.sanitized(videoId)).part-\(UUID().uuidString)")
        do {
            if Task.isCancelled { throw CancellationError() }
            self.activeDownloads[videoId] = .downloading(progress: 0)

            // Zero-network fast path: already in the LRU cache — copy it over.
            if let cached = await LocalTrackCache.shared.cachedTrack(for: videoId) {
                guard !Task.isCancelled else { throw CancellationError() }
                try? FileManager.default.removeItem(at: tempURL)
                try FileManager.default.copyItem(at: cached.fileURL, to: tempURL)
                _ = try self.registerDownloadedFile(
                    song: song,
                    from: tempURL,
                    bitrateKbps: cached.bitrateKbps,
                    codecLabel: cached.codecLabel,
                    loudnessDB: cached.loudnessDB
                )
                self.finishDownload(videoId: videoId)
                return
            }

            guard !Task.isCancelled else { throw CancellationError() }
            let stream = try await StreamResolver.shared.resolveAudio(
                videoId: song.videoId,
                preferHighQuality: true,
                preferVideo: false,
                authProvider: {
                    let material = await NativeCookieStore.shared.authMaterial(for: "youtube.com")
                    guard let cookieHeader = material.cookieHeader, !cookieHeader.isEmpty,
                          let sapisid = material.sapisid, !sapisid.isEmpty
                    else { return nil }
                    return StreamAuthContext(cookieHeader: cookieHeader, sapisid: sapisid, brandId: nil)
                }
            )
            guard !Task.isCancelled else { throw CancellationError() }
            if stream.isHLS {
                throw DownloadFailure.hlsOnly
            }
            try await self.streamToTempFile(stream: stream, tempURL: tempURL, videoId: videoId)
            guard !Task.isCancelled else { throw CancellationError() }
            _ = try self.registerDownloadedFile(
                song: song,
                from: tempURL,
                bitrateKbps: stream.bitrateKbps,
                codecLabel: stream.codecLabel,
                loudnessDB: stream.loudnessDB
            )
            self.finishDownload(videoId: videoId)
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: tempURL)
            self.finishDownload(videoId: videoId)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            self.activeDownloads[videoId] = .failed(error.localizedDescription)
            self.finishDownload(videoId: videoId, keepFailure: true)
        }
    }

    /// Streams the body to `tempURL` in 64 KiB chunks, reporting progress in
    /// ~5% steps, so even large tracks never take more than ~1 MB of RAM.
    private func streamToTempFile(stream: ResolvedStream, tempURL: URL, videoId: String) async throws {
        var request = URLRequest(url: stream.audioURL)
        for (field, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil, !stream.userAgent.isEmpty {
            request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        }
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw DownloadFailure.missingSource
        }
        let expected = (response as? HTTPURLResponse)?.expectedContentLength ?? -1
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: tempURL)
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
            throw DownloadFailure.missingSource
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var received: Int64 = 0
        var lastReported = -1.0
        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            buffer.append(byte)
            received += 1
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            if expected > 0 {
                let progress = Double(received) / Double(expected)
                if progress - lastReported >= 0.05 || progress >= 1, lastReported != 1 {
                    lastReported = progress
                    self.activeDownloads[videoId] = .downloading(progress: min(progress, 1))
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        try handle.close()
        guard received > 0 else { throw DownloadFailure.empty }
    }

    // MARK: - Persistence & artwork

    private func warmArtwork(for song: Song) {
        guard let url = song.thumbnailURL ?? song.fallbackThumbnailURL else { return }
        Task(priority: .utility) {
            _ = await ImageCache.shared.image(for: url)
        }
    }

    private var indexURL: URL {
        self.directory.appendingPathComponent("index.json")
    }

    private func saveIndex() {
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let sorted = self.tracks.sorted { $0.downloadedAt > $1.downloadedAt }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(sorted) else { return }
        try? data.write(to: self.indexURL, options: [.atomic])
    }

    private nonisolated static func loadIndex(from url: URL) -> [DownloadedTrack] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([DownloadedTrack].self, from: data)
        else { return [] }
        return decoded
    }

    private nonisolated static func sanitized(_ videoId: String) -> String {
        let mapped = videoId.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_" ? character : "_"
        }
        let result = String(mapped)
        return result.isEmpty ? "unknown" : result
    }
}
