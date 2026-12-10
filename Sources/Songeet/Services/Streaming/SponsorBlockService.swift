import CryptoKit
import Foundation

enum SponsorBlockCategory: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case musicOfftopic = "music_offtopic"
    case sponsor
    case intro
    case outro
    case selfpromo
    case interaction

    var id: String {
        self.rawValue
    }

    var displayName: String {
        switch self {
        case .musicOfftopic: String(localized: "Non-Music Sections")
        case .sponsor: String(localized: "Sponsor")
        case .intro: String(localized: "Intro / Intermission")
        case .outro: String(localized: "Outro / Credits")
        case .selfpromo: String(localized: "Self-Promotion")
        case .interaction: String(localized: "Interaction Reminders")
        }
    }

    static let defaultEnabled: Set<SponsorBlockCategory> = [.musicOfftopic, .sponsor, .intro, .outro]
}

struct SponsorBlockSegment: Sendable, Equatable, Codable {
    let uuid: String
    let category: SponsorBlockCategory
    let startTime: TimeInterval
    let endTime: TimeInterval

    func contains(_ time: TimeInterval) -> Bool {
        time >= self.startTime && time < self.endTime - 0.35
    }
}

private struct SponsorBlockSegmentDTO: Decodable {
    let uuid: String?
    let category: String?
    let segment: [Double]?
    let actionType: String?

    enum CodingKeys: String, CodingKey {
        case uuid = "UUID"
        case category
        case segment
        case actionType
    }

    func makeSegment() -> SponsorBlockSegment? {
        if let actionType, actionType != "skip" { return nil }
        guard let uuid = self.uuid, !uuid.isEmpty,
              let categoryRaw = self.category,
              let category = SponsorBlockCategory(rawValue: categoryRaw),
              let segment = self.segment, segment.count >= 2
        else { return nil }
        let start = segment[0]
        let end = segment[1]
        guard end > start, start.isFinite, end.isFinite else { return nil }
        return SponsorBlockSegment(uuid: uuid, category: category, startTime: start, endTime: end)
    }
}

private struct SponsorBlockHashResponseEntry: Decodable {
    let videoID: String?
    let segments: [SponsorBlockSegmentDTO]?
    // Flat fallback fields, in case an entry itself describes a segment.
    let uuid: String?
    let category: String?
    let segment: [Double]?
    let actionType: String?

    enum CodingKeys: String, CodingKey {
        case videoID
        case segments
        case uuid = "UUID"
        case category
        case segment
        case actionType
    }

    var flatSegmentDTO: SponsorBlockSegmentDTO {
        SponsorBlockSegmentDTO(uuid: self.uuid, category: self.category, segment: self.segment, actionType: self.actionType)
    }
}

actor SponsorBlockService {
    static let shared = SponsorBlockService()

    private struct CacheEntry {
        let segments: [SponsorBlockSegment]
        let fetchedAt: Date
    }

    private static let cacheCapacity = 64
    private static let cacheTTL: TimeInterval = 30 * 60

    private var cache: [String: CacheEntry] = [:]
    private var cacheOrder: [String] = []

    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    nonisolated static func hashPrefix(for videoId: String) -> String {
        let digest = SHA256.hash(data: Data(videoId.utf8))
        return digest.prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func parseHashResponse(_ data: Data, videoId: String) -> [SponsorBlockSegment] {
        guard let entries = try? JSONDecoder().decode([SponsorBlockHashResponseEntry].self, from: data) else {
            return []
        }
        var segments: [SponsorBlockSegment] = []
        for entry in entries {
            guard entry.videoID == videoId else { continue }
            if let nested = entry.segments {
                for dto in nested {
                    if let segment = dto.makeSegment() {
                        segments.append(segment)
                    }
                }
            } else if let segment = entry.flatSegmentDTO.makeSegment() {
                segments.append(segment)
            }
        }
        return segments.sorted { $0.startTime < $1.startTime }
    }

    func segments(for videoId: String, categories: Set<SponsorBlockCategory>) async -> [SponsorBlockSegment] {
        guard !videoId.isEmpty, !categories.isEmpty else { return [] }
        if Task.isCancelled { return [] }

        let cacheKey = Self.cacheKey(videoId: videoId, categories: categories)
        if let cached = self.cachedSegments(for: cacheKey) {
            return cached
        }

        guard let url = Self.makeURL(videoId: videoId, categories: categories) else { return [] }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.httpMethod = "GET"

        do {
            let (data, response) = try await self.session.data(for: request)
            if Task.isCancelled { return [] }
            guard let httpResponse = response as? HTTPURLResponse else { return [] }
            if httpResponse.statusCode == 404 {
                self.store([], for: cacheKey)
                return []
            }
            guard (200 ..< 300).contains(httpResponse.statusCode) else { return [] }

            let parsed = Self.parseHashResponse(data, videoId: videoId)
            let filtered = parsed.filter { categories.contains($0.category) }
            if Task.isCancelled { return [] }
            self.store(filtered, for: cacheKey)
            return filtered
        } catch {
            return []
        }
    }

    private static func makeURL(videoId: String, categories: Set<SponsorBlockCategory>) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "sponsor.ajay.app"
        components.path = "/api/skipSegments/\(Self.hashPrefix(for: videoId))"

        let rawValues = categories.map(\.rawValue).sorted()
        guard let data = try? JSONSerialization.data(withJSONObject: rawValues),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        components.queryItems = [URLQueryItem(name: "categories", value: json)]
        return components.url
    }

    private static func cacheKey(videoId: String, categories: Set<SponsorBlockCategory>) -> String {
        let rawValues = categories.map(\.rawValue).sorted().joined(separator: ",")
        return "\(videoId)|\(rawValues)"
    }

    private func cachedSegments(for key: String) -> [SponsorBlockSegment]? {
        guard let entry = self.cache[key] else { return nil }
        guard Date().timeIntervalSince(entry.fetchedAt) < Self.cacheTTL else {
            self.cache.removeValue(forKey: key)
            self.cacheOrder.removeAll { $0 == key }
            return nil
        }
        self.touch(key)
        return entry.segments
    }

    private func store(_ segments: [SponsorBlockSegment], for key: String) {
        self.cache[key] = CacheEntry(segments: segments, fetchedAt: Date())
        self.touch(key)
        while self.cache.count > Self.cacheCapacity, let oldest = self.cacheOrder.first {
            self.cacheOrder.removeFirst()
            self.cache.removeValue(forKey: oldest)
        }
        // Defensive: keep order in sync if duplicate removal left it stale.
        if self.cacheOrder.count > Self.cacheCapacity {
            let excess = self.cacheOrder.count - Self.cacheCapacity
            let removed = Array(self.cacheOrder.prefix(excess))
            self.cacheOrder.removeFirst(excess)
            for key in removed {
                self.cache.removeValue(forKey: key)
            }
        }
    }

    private func touch(_ key: String) {
        self.cacheOrder.removeAll { $0 == key }
        self.cacheOrder.append(key)
    }
}
