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

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        return URLSession(
            configuration: configuration,
            delegate: TrackDownloadSessionDelegate.shared,
            delegateQueue: TrackDownloadSessionDelegate.shared.delegateQueue
        )
    }()

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var queuedSongs: [Song] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tracksByVideoId: [String: DownloadedTrack] = [:]

    init(
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Sangeet/Downloads", isDirectory: true)
    ) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.tracks = Self.loadIndex(from: directory.appendingPathComponent("index.json"))
            .sorted { $0.downloadedAt > $1.downloadedAt }
        self.tracksByVideoId = Dictionary(
            self.tracks.map { ($0.song.videoId, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    // MARK: - Lookup

    func isDownloaded(_ videoId: String) -> Bool {
        self.tracksByVideoId[videoId] != nil
    }

    func downloadedTrack(for videoId: String) -> DownloadedTrack? {
        self.tracksByVideoId[videoId]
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
        self.tracksByVideoId[videoId] = nil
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
        self.tracksByVideoId.removeAll()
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
        self.tracksByVideoId[song.videoId] = track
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

    func reportDownloadProgress(_ progress: Double, videoId: String) {
        self.activeDownloads[videoId] = .downloading(progress: progress)
    }

    /// Downloads straight to `tempURL` on the shared delegate session
    /// (CFNetwork streams to disk, so RAM stays small), reporting progress
    /// in ~5% steps via the session delegate.
    private func streamToTempFile(stream: ResolvedStream, tempURL: URL, videoId: String) async throws {
        var request = URLRequest(url: stream.audioURL)
        for (field, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil, !stream.userAgent.isEmpty {
            request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        }
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: tempURL)
        guard !Task.isCancelled else { throw CancellationError() }
        let task = Self.downloadSession.downloadTask(with: request)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let context = TrackDownloadSessionDelegate.Context(
                        manager: self,
                        tempURL: tempURL,
                        videoId: videoId,
                        continuation: continuation
                    )
                    TrackDownloadSessionDelegate.shared.register(context, forTaskIdentifier: task.taskIdentifier)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch let error as TrackDownloadDelegateError {
            switch error {
            case .empty:
                throw DownloadFailure.empty
            case .httpStatus(_), .missingSource:
                throw DownloadFailure.missingSource
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    // MARK: - Persistence & artwork

    private func warmArtwork(for song: Song) {
        guard let url = song.thumbnailURL ?? song.fallbackThumbnailURL else { return }
        Task(priority: .utility) {
            _ = await ImageCache.shared.image(for: url, targetSize: CGSize(width: 160, height: 160))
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

private enum TrackDownloadDelegateError: Error {
    case empty
    case httpStatus(Int)
    case missingSource
}

/// Shared `URLSessionDownloadDelegate` for `TrackDownloadManager`'s static
/// download session. One instance multiplexes per-task state by
/// `taskIdentifier`; callbacks run on the session's serial delegate queue
/// and the continuation is resumed exactly once.
private final class TrackDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = TrackDownloadSessionDelegate()

    let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "com.sangeet.trackdownload.delegate"
        return queue
    }()

    private let lock = NSLock()
    private var contexts: [Int: Context] = [:]

    final class Context: @unchecked Sendable {
        weak var manager: TrackDownloadManager?
        let tempURL: URL
        let videoId: String
        let continuation: CheckedContinuation<Void, Error>
        var lastReported: Double = -1
        var didResume = false

        init(manager: TrackDownloadManager, tempURL: URL, videoId: String, continuation: CheckedContinuation<Void, Error>) {
            self.manager = manager
            self.tempURL = tempURL
            self.videoId = videoId
            self.continuation = continuation
        }
    }

    func register(_ context: Context, forTaskIdentifier identifier: Int) {
        self.lock.lock()
        self.contexts[identifier] = context
        self.lock.unlock()
    }

    private func context(for task: URLSessionTask) -> Context? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.contexts[task.taskIdentifier]
    }

    private func resume(_ context: Context, with result: Result<Void, Error>) {
        self.lock.lock()
        guard !context.didResume else {
            self.lock.unlock()
            return
        }
        context.didResume = true
        let continuation = context.continuation
        self.lock.unlock()
        switch result {
        case .success:
            continuation.resume()
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        self.lock.lock()
        guard let context = self.contexts[downloadTask.taskIdentifier] else {
            self.lock.unlock()
            return
        }
        guard (progress - context.lastReported >= 0.05 || progress >= 1), context.lastReported != 1 else {
            self.lock.unlock()
            return
        }
        context.lastReported = progress
        let manager = context.manager
        let videoId = context.videoId
        self.lock.unlock()
        let clamped = min(progress, 1)
        Task { @MainActor in
            manager?.reportDownloadProgress(clamped, videoId: videoId)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let context = self.context(for: downloadTask) else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            self.resume(context, with: .failure(TrackDownloadDelegateError.httpStatus(http.statusCode)))
            return
        }
        do {
            try FileManager.default.createDirectory(at: context.tempURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: context.tempURL)
            do {
                try FileManager.default.moveItem(at: location, to: context.tempURL)
            } catch {
                try FileManager.default.copyItem(at: location, to: context.tempURL)
            }
            let size = (try? context.tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 0 else {
                self.resume(context, with: .failure(TrackDownloadDelegateError.empty))
                return
            }
            self.resume(context, with: .success(()))
        } catch {
            self.resume(context, with: .failure(TrackDownloadDelegateError.missingSource))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        self.lock.lock()
        let context = self.contexts.removeValue(forKey: task.taskIdentifier)
        self.lock.unlock()
        guard let context else { return }
        if let error {
            self.resume(context, with: .failure(error))
        } else {
            // didFinishDownloadingTo resumes on success; if it never ran,
            // fail rather than letting the caller touch a missing file.
            self.resume(context, with: .failure(TrackDownloadDelegateError.missingSource))
        }
    }
}
