import CryptoKit
import Foundation

@MainActor
final class APICache {
    static let shared = APICache()

    enum TTL {
        static let home: TimeInterval = 5 * 60
        static let playlist: TimeInterval = 30 * 60
        static let artist: TimeInterval = 60 * 60
        static let search: TimeInterval = 2 * 60
        static let library: TimeInterval = 5 * 60
        static let lyrics: TimeInterval = 24 * 60 * 60
        static let songMetadata: TimeInterval = 30 * 60
    }

    static let mutationPrefixes = ["browse:", "next:", "like:", "playlist/get_add_to_playlist:"]

    // JSON values are stored as serialized UTF-8 Data rather than decoded
    // enum/dictionary trees, which would otherwise burn tens of MB of heap.
    // Large Data / JSON payloads are LZFSE-compressed on write.
    private enum StoredValue {
        case value(any Sendable)
        case jsonData(Data, compressed: Bool)
        case rawData(Data, compressed: Bool)

        var byteCount: Int {
            switch self {
            case let .value(value):
                if let data = value as? Data { return data.count }
                if let string = value as? String { return string.utf8.count }
                return 0
            case let .jsonData(data, _):
                return data.count
            case let .rawData(data, _):
                return data.count
            }
        }
    }

    private struct Entry {
        let value: StoredValue
        let requestedAt: ContinuousClock.Instant
        let expiresAt: ContinuousClock.Instant
        var lastAccessed: ContinuousClock.Instant
    }

    private static let maxEntries = 16
    private static let maxTotalBytes = 8 * 1024 * 1024
    private static let compressionThreshold = 4096

    private static func compressedIfNeeded(_ data: Data) -> (payload: Data, compressed: Bool) {
        guard data.count > Self.compressionThreshold,
              let compressed = try? (data as NSData).compressed(using: .lzfse) as Data,
              compressed.count < data.count
        else { return (data, false) }
        return (compressed, true)
    }

    private static func decompressedIfNeeded(_ data: Data, compressed: Bool) -> Data {
        guard compressed else { return data }
        return (try? (data as NSData).decompressed(using: .lzfse) as Data) ?? data
    }

    private var entries: [String: Entry] = [:]
    private var invalidations: [String: ContinuousClock.Instant] = [:]

    var count: Int {
        self.entries.count
    }

    func get<Value: Sendable>(_ key: String, as _: Value.Type = Value.self) -> Value? {
        guard var entry = self.entries[key] else { return nil }
        let now = ContinuousClock.now
        guard entry.expiresAt > now else {
            self.entries[key] = nil
            return nil
        }
        entry.lastAccessed = now
        self.entries[key] = entry
        switch entry.value {
        case let .value(value):
            return value as? Value
        case let .jsonData(data, compressed):
            guard Value.self == JSON.self else { return nil }
            let decompressed = Self.decompressedIfNeeded(data, compressed: compressed)
            guard let json = try? JSON(data: decompressed) else { return nil }
            return (json as Any) as? Value
        case let .rawData(data, compressed):
            guard Value.self == Data.self else { return nil }
            let decompressed = Self.decompressedIfNeeded(data, compressed: compressed)
            return (decompressed as Any) as? Value
        }
    }

    func getRawJSONData(_ key: String) -> Data? {
        guard var entry = self.entries[key] else { return nil }
        let now = ContinuousClock.now
        guard entry.expiresAt > now else {
            self.entries[key] = nil
            return nil
        }
        entry.lastAccessed = now
        self.entries[key] = entry
        switch entry.value {
        case let .value(value):
            return value as? Data
        case let .jsonData(data, compressed):
            return Self.decompressedIfNeeded(data, compressed: compressed)
        case let .rawData(data, compressed):
            return Self.decompressedIfNeeded(data, compressed: compressed)
        }
    }

    func set(_ key: String, _ value: some Sendable, ttl: TimeInterval, requestedAt: ContinuousClock.Instant = .now) {
        let invalidated = self.invalidations.contains { key.hasPrefix($0.key) && $0.value >= requestedAt }
        guard !invalidated, (self.entries[key]?.requestedAt ?? requestedAt) <= requestedAt else { return }
        let now = ContinuousClock.now
        self.entries = self.entries.filter { $0.value.expiresAt > now }
        if self.entries[key] == nil, self.entries.count >= Self.maxEntries,
           let oldest = self.entries.min(by: { $0.value.lastAccessed < $1.value.lastAccessed })?.key
        {
            self.entries[oldest] = nil
        }
        let stored: StoredValue
        if let json = (value as Any) as? JSON, let data = try? json.data() {
            let compressed = Self.compressedIfNeeded(data)
            stored = .jsonData(compressed.payload, compressed: compressed.compressed)
        } else if let data = (value as Any) as? Data {
            let compressed = Self.compressedIfNeeded(data)
            stored = .rawData(compressed.payload, compressed: compressed.compressed)
        } else {
            stored = .value(value)
        }
        self.entries[key] = Entry(value: stored, requestedAt: requestedAt, expiresAt: now + .seconds(ttl), lastAccessed: now)
        self.evictToFitByteBudget(keeping: key)
    }

    func setRawJSONData(_ key: String, data: Data, ttl: TimeInterval, requestedAt: ContinuousClock.Instant = .now) {
        let invalidated = self.invalidations.contains { key.hasPrefix($0.key) && $0.value >= requestedAt }
        guard !invalidated, (self.entries[key]?.requestedAt ?? requestedAt) <= requestedAt else { return }
        let now = ContinuousClock.now
        self.entries = self.entries.filter { $0.value.expiresAt > now }
        if self.entries[key] == nil, self.entries.count >= Self.maxEntries,
           let oldest = self.entries.min(by: { $0.value.lastAccessed < $1.value.lastAccessed })?.key
        {
            self.entries[oldest] = nil
        }
        let compressed = Self.compressedIfNeeded(data)
        let stored: StoredValue = .jsonData(compressed.payload, compressed: compressed.compressed)
        self.entries[key] = Entry(value: stored, requestedAt: requestedAt, expiresAt: now + .seconds(ttl), lastAccessed: now)
        self.evictToFitByteBudget(keeping: key)
    }

    private func evictToFitByteBudget(keeping protectedKey: String) {
        var totalBytes = self.entries.values.reduce(0) { $0 + $1.value.byteCount }
        guard totalBytes > Self.maxTotalBytes else { return }
        let leastRecentlyAccessed = self.entries
            .sorted { $0.value.lastAccessed < $1.value.lastAccessed }
            .map(\.key)
        for candidateKey in leastRecentlyAccessed where candidateKey != protectedKey {
            if totalBytes <= Self.maxTotalBytes { break }
            guard let removed = self.entries.removeValue(forKey: candidateKey) else { continue }
            totalBytes -= removed.value.byteCount
        }
    }

    func pruneExpired() {
        let now = ContinuousClock.now
        self.entries = self.entries.filter { $0.value.expiresAt > now }
    }

    func trimForBackground() {
        self.pruneExpired()
        guard self.entries.count > 4 else { return }
        let keep = Set(self.entries
            .sorted { $0.value.lastAccessed > $1.value.lastAccessed }
            .prefix(4)
            .map(\.key))
        self.entries = self.entries.filter { keep.contains($0.key) }
    }

    func invalidateAll() {
        self.invalidate(matching: "")
    }

    func invalidate(matching prefix: String) {
        self.entries = self.entries.filter { !$0.key.hasPrefix(prefix) }
        self.invalidations[prefix] = .now
    }

    func invalidateMutationCaches() {
        Self.mutationPrefixes.forEach(self.invalidate(matching:))
    }

    static func key(endpoint: String, body: JSON, scope: String) -> String? {
        guard var data = try? body.data() else { return nil }
        data.append(0)
        data.append(Data(scope.utf8))
        let hash = SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(endpoint):\(hash)"
    }
}
