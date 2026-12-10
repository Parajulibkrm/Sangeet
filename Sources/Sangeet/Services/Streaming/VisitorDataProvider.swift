import Foundation

/// Scrapes music.youtube.com for the anonymous visitor ID and WEB_REMIX client
/// version, cached on disk for 24 hours.
actor VisitorDataProvider {
    static let shared = VisitorDataProvider()

    private struct Cache: Codable, Sendable {
        var visitorData: String
        var clientVersion: String
        var fetchedAt: TimeInterval
    }

    private static let fallbackClientVersion = "1.20261006.10.00"
    private static let ttl: TimeInterval = 24 * 3600

    private let session: URLSession
    private var memoryCache: Cache?

    init() {
        self.session = URLSession(configuration: APISessionConfiguration.make())
        self.memoryCache = Self.loadFromDisk()
    }

    func visitorData(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let cached = self.freshCache(), !cached.visitorData.isEmpty {
            return cached.visitorData
        }
        do {
            let fetched = try await self.scrape()
            self.memoryCache = fetched
            Self.saveToDisk(fetched)
            return fetched.visitorData
        } catch {
            // A stale visitor ID beats none at all.
            if let cached = self.memoryCache ?? Self.loadFromDisk(), !cached.visitorData.isEmpty {
                self.memoryCache = cached
                return cached.visitorData
            }
            throw StreamResolutionError.network("Couldn't get a YouTube visitor ID: \(error.localizedDescription)")
        }
    }

    func clientVersion() async -> String {
        if let cached = self.freshCache(), !cached.clientVersion.isEmpty {
            return cached.clientVersion
        }
        _ = try? await self.visitorData()
        if let cached = self.memoryCache ?? Self.loadFromDisk(), !cached.clientVersion.isEmpty {
            return cached.clientVersion
        }
        return Self.fallbackClientVersion
    }

    // MARK: - Scraping

    private func scrape() async throws -> Cache {
        var request = URLRequest(url: URL(string: "https://music.youtube.com/")!)
        request.setValue(APISessionConfiguration.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("SOCS=CAISAiAD", forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 20
        let (data, response) = try await self.session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw StreamResolutionError.network("music.youtube.com answered HTTP \(http.statusCode)")
        }
        guard let html = String(data: data, encoding: .utf8) else {
            throw StreamResolutionError.network("music.youtube.com answered with unreadable content")
        }
        guard let visitorData = Self.between(html, "\"VISITOR_DATA\":\"", "\""), !visitorData.isEmpty else {
            throw StreamResolutionError.network("No visitor data on the music.youtube.com page")
        }
        let version = Self.between(html, "\"INNERTUBE_CLIENT_VERSION\":\"", "\"")
            ?? Self.between(html, "\"INNERTUBE_CONTEXT_CLIENT_VERSION\":\"", "\"")
            ?? Self.fallbackClientVersion
        DiagnosticsLogger.player.info("music.youtube.com client \(version, privacy: .public)")
        return Cache(
            visitorData: visitorData,
            clientVersion: version,
            fetchedAt: Date().timeIntervalSince1970
        )
    }

    private static func between(_ text: String, _ start: String, _ end: String) -> String? {
        guard let startRange = text.range(of: start) else { return nil }
        let rest = text[startRange.upperBound...]
        guard let endRange = rest.range(of: end) else { return nil }
        return String(rest[..<endRange.lowerBound])
    }

    // MARK: - Cache

    private func freshCache() -> Cache? {
        let cached = self.memoryCache ?? Self.loadFromDisk()
        guard let cached else { return nil }
        self.memoryCache = cached
        guard Date().timeIntervalSince1970 - cached.fetchedAt < Self.ttl else { return nil }
        return cached
    }

    private static var cacheFile: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Sangeet", isDirectory: true)
            .appendingPathComponent("visitor-data.json")
    }

    private static func loadFromDisk() -> Cache? {
        guard let data = try? Data(contentsOf: self.cacheFile) else { return nil }
        return try? JSONDecoder().decode(Cache.self, from: data)
    }

    private static func saveToDisk(_ cache: Cache) {
        let file = self.cacheFile
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(cache) {
            try? data.write(to: file, options: [.atomic])
        }
    }
}
