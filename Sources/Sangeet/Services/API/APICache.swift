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
    private enum StoredValue {
        case value(any Sendable)
        case jsonData(Data)
    }

    private struct Entry {
        let value: StoredValue
        let requestedAt: ContinuousClock.Instant
        let expiresAt: ContinuousClock.Instant
        var lastAccessed: ContinuousClock.Instant
    }

    private static let maxEntries = 16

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
        case let .jsonData(data):
            guard Value.self == JSON.self, let json = try? JSON(data: data) else { return nil }
            return (json as Any) as? Value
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
        let stored: StoredValue = if let json = (value as Any) as? JSON, let data = try? json.data() {
            .jsonData(data)
        } else {
            .value(value)
        }
        self.entries[key] = Entry(value: stored, requestedAt: requestedAt, expiresAt: now + .seconds(ttl), lastAccessed: now)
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
