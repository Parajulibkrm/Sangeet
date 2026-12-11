import Foundation

struct CachedTrackInfo: Sendable, Equatable {
    let fileURL: URL
    let bitrateKbps: Int?
    let codecLabel: String?
    let loudnessDB: Float?
    let fileSizeBytes: Int64
    let durationSeconds: TimeInterval?

    init(
        fileURL: URL,
        bitrateKbps: Int?,
        codecLabel: String?,
        loudnessDB: Float?,
        fileSizeBytes: Int64,
        durationSeconds: TimeInterval? = nil
    ) {
        self.fileURL = fileURL
        self.bitrateKbps = bitrateKbps
        self.codecLabel = codecLabel
        self.loudnessDB = loudnessDB
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
    }
}

/// Bounded LRU disk cache for resolved audio streams, so recently played
/// tracks can replay instantly with zero network calls. Metadata lives in
/// `index.json`; bodies are `<sanitizedVideoId>.m4a` files in the cache dir.
actor LocalTrackCache {
    static let shared = LocalTrackCache()

    private static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }()

    private struct Entry: Codable, Sendable {
        var fileName: String
        var fileSizeBytes: Int64
        var lastAccessedAt: Date
        var bitrateKbps: Int?
        var codecLabel: String?
        var loudnessDB: Float?
        var durationSeconds: TimeInterval?
    }

    private let directory: URL
    private var maxDiskBytes: Int64
    private var index: [String: Entry] = [:]
    private var inFlight: [String: Task<Void, Never>] = [:]

    init(
        directory: URL = URL.cachesDirectory.appending(path: "com.sangeet.trackcache", directoryHint: .isDirectory),
        maxDiskBytes: Int64 = 500 * 1024 * 1024
    ) {
        self.directory = directory
        self.maxDiskBytes = maxDiskBytes
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.index = Self.loadIndex(from: directory.appending(path: "index.json"))
    }

    // MARK: - Lookup

    func cachedTrack(for videoId: String) -> CachedTrackInfo? {
        guard var entry = self.index[videoId] else { return nil }
        let url = self.directory.appending(path: entry.fileName)
        guard FileManager.default.fileExists(atPath: url.path) else {
            self.index[videoId] = nil
            try? self.saveIndex()
            return nil
        }
        entry.lastAccessedAt = Date()
        self.index[videoId] = entry
        return CachedTrackInfo(
            fileURL: url,
            bitrateKbps: entry.bitrateKbps,
            codecLabel: entry.codecLabel,
            loudnessDB: entry.loudnessDB,
            fileSizeBytes: entry.fileSizeBytes,
            durationSeconds: entry.durationSeconds
        )
    }

    func diskUsageBytes() -> Int64 {
        self.index.values.reduce(0) { $0 + $1.fileSizeBytes }
    }

    func cachedCount() -> Int {
        self.index.count
    }

    // MARK: - Storage

    func store(
        videoId: String,
        from tempURL: URL,
        bitrateKbps: Int?,
        codecLabel: String?,
        loudnessDB: Float?,
        durationSeconds: TimeInterval? = nil
    ) throws -> CachedTrackInfo {
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        guard FileManager.default.fileExists(atPath: tempURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let fileName = Self.fileName(for: videoId)
        let destination = self.directory.appending(path: fileName)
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
        let size = Self.fileSize(at: destination)
        self.index[videoId] = Entry(
            fileName: fileName,
            fileSizeBytes: size,
            lastAccessedAt: Date(),
            bitrateKbps: bitrateKbps,
            codecLabel: codecLabel,
            loudnessDB: loudnessDB,
            durationSeconds: durationSeconds
        )
        self.evictUntilWithinCap(protecting: videoId)
        try self.saveIndex()
        return CachedTrackInfo(
            fileURL: destination,
            bitrateKbps: bitrateKbps,
            codecLabel: codecLabel,
            loudnessDB: loudnessDB,
            fileSizeBytes: size,
            durationSeconds: durationSeconds
        )
    }

    func cacheInBackground(stream: ResolvedStream) {
        guard self.maxDiskBytes > 0, !stream.isHLS else { return }
        let videoId = stream.videoId
        guard self.inFlight[videoId] == nil else { return }
        if let entry = self.index[videoId],
           FileManager.default.fileExists(atPath: self.directory.appending(path: entry.fileName).path)
        {
            return
        }
        let directory = self.directory
        let cache = self
        let task = Task.detached(priority: .utility) {
            let tempURL = directory.appending(path: ".\(LocalTrackCache.sanitized(videoId)).part-\(UUID().uuidString)")
            do {
                try await LocalTrackCache.downloadToTemp(stream: stream, tempURL: tempURL)
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: tempURL)
                    await cache.finishInFlight(videoId)
                    return
                }
                _ = try await cache.store(
                    videoId: videoId,
                    from: tempURL,
                    bitrateKbps: stream.bitrateKbps,
                    codecLabel: stream.codecLabel,
                    loudnessDB: stream.loudnessDB,
                    durationSeconds: stream.durationSeconds
                )
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
            }
            await cache.finishInFlight(videoId)
        }
        self.inFlight[videoId] = task
    }

    func setMaxDiskBytes(_ bytes: Int64) {
        self.maxDiskBytes = bytes
        if bytes <= 0 {
            self.clearAll()
            return
        }
        self.evictUntilWithinCap(protecting: nil)
        try? self.saveIndex()
    }

    func clearAll() {
        for task in self.inFlight.values { task.cancel() }
        self.inFlight.removeAll()
        for entry in self.index.values {
            try? FileManager.default.removeItem(at: self.directory.appending(path: entry.fileName))
        }
        self.index.removeAll()
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? self.saveIndex()
    }

    // MARK: - Internals

    private func finishInFlight(_ videoId: String) {
        self.inFlight[videoId] = nil
    }

    private var totalBytes: Int64 {
        self.index.values.reduce(0) { $0 + $1.fileSizeBytes }
    }

    private func evictUntilWithinCap(protecting protectedId: String?) {
        guard self.maxDiskBytes > 0 else { return }
        var remainingBytes = self.totalBytes
        guard remainingBytes > self.maxDiskBytes else { return }
        let oldestFirst = self.index.sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
        for victim in oldestFirst where remainingBytes > self.maxDiskBytes {
            guard victim.key != protectedId else { continue }
            self.index[victim.key] = nil
            try? FileManager.default.removeItem(at: self.directory.appending(path: victim.value.fileName))
            remainingBytes -= victim.value.fileSizeBytes
        }
    }

    private func saveIndex() throws {
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self.index)
        try data.write(to: self.directory.appending(path: "index.json"), options: [.atomic])
    }

    private nonisolated static func loadIndex(from url: URL) -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded
    }

    private nonisolated static func sanitized(_ videoId: String) -> String {
        let mapped = videoId.map { character -> Character in
            character.isLetter || character.isNumber || character == "-" || character == "_" ? character : "_"
        }
        let result = String(mapped)
        return result.isEmpty ? "unknown" : result
    }

    private nonisolated static func fileName(for videoId: String) -> String {
        "\(self.sanitized(videoId)).m4a"
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// Downloads `stream.audioURL` straight to disk on the shared session
    /// (`urlCache = nil`), verifying HTTP 200 and a non-trivial payload
    /// before the caller stores it atomically.
    nonisolated private static func downloadToTemp(stream: ResolvedStream, tempURL: URL) async throws {
        var request = URLRequest(url: stream.audioURL)
        for (field, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil, !stream.userAgent.isEmpty {
            request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        }
        let (downloadedTempURL, response) = try await Self.downloadSession.download(for: request)
        guard !Task.isCancelled else {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            throw CancellationError()
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            throw CocoaError(.fileReadCorruptFile)
        }
        guard Self.fileSize(at: downloadedTempURL) > 4096 else {
            try? FileManager.default.removeItem(at: downloadedTempURL)
            throw CocoaError(.fileReadCorruptFile)
        }
        try? FileManager.default.removeItem(at: tempURL)
        do {
            try FileManager.default.moveItem(at: downloadedTempURL, to: tempURL)
        } catch {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: downloadedTempURL)
                throw CancellationError()
            }
            do {
                try FileManager.default.copyItem(at: downloadedTempURL, to: tempURL)
                try? FileManager.default.removeItem(at: downloadedTempURL)
            } catch {
                try? FileManager.default.removeItem(at: downloadedTempURL)
                throw error
            }
        }
    }
}
