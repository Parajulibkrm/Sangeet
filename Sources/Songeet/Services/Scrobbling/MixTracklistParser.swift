import Foundation

@MainActor
final class MixTracklistParser {
    private static let maxCachedEntries = 24
    private static let clientVersion = "2.20251120.01.00"
    private static let requestTimeout: TimeInterval = 8

    private let session: URLSession
    private var cache: [String: MixTracklist] = [:]
    private var cacheOrder: [String] = []
    private var inFlightTasks: [String: Task<MixTracklist?, Never>] = [:]

    init() {
        let configuration = APISessionConfiguration.make()
        configuration.timeoutIntervalForRequest = Self.requestTimeout
        configuration.timeoutIntervalForResource = Self.requestTimeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func parseTracklist(videoId: String) async -> MixTracklist? {
        if let cached = self.cache[videoId] {
            return cached
        }
        if let inFlight = self.inFlightTasks[videoId] {
            return await inFlight.value
        }
        let task = Task<MixTracklist?, Never> {
            await self.fetchTracklist(videoId: videoId)
        }
        self.inFlightTasks[videoId] = task
        let result = await task.value
        self.inFlightTasks[videoId] = nil
        return result
    }

    func hasCachedResult(for videoId: String) -> Bool {
        self.cache[videoId] != nil
    }

    private func fetchTracklist(videoId: String) async -> MixTracklist? {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false") else { return nil }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: Self.requestTimeout
        )
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(APISessionConfiguration.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("1", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        let body: JSON = [
            "context": [
                "client": [
                    "clientName": "WEB",
                    "clientVersion": .string(Self.clientVersion),
                    "hl": "en",
                    "gl": "US",
                ],
            ],
            "videoId": .string(videoId),
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        do {
            request.httpBody = try body.data()
        } catch {
            return nil
        }
        do {
            let (data, response) = try await self.session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, !(200 ... 299).contains(httpResponse.statusCode) {
                return nil
            }
            guard let json = try? JSON(data: data) else { return nil }
            let result = Self.parseNextResponse(json, videoId: videoId)
            if let result {
                self.storeInCache(result, for: videoId)
            }
            return result
        } catch {
            return nil
        }
    }

    private func storeInCache(_ tracklist: MixTracklist, for videoId: String) {
        if self.cache[videoId] == nil {
            self.cacheOrder.append(videoId)
        }
        self.cache[videoId] = tracklist
        while self.cache.count > Self.maxCachedEntries, !self.cacheOrder.isEmpty {
            let oldest = self.cacheOrder.removeFirst()
            self.cache.removeValue(forKey: oldest)
        }
    }

    nonisolated static func parseNextResponse(_ json: JSON, videoId: String) -> MixTracklist? {
        if let chapters = Self.chapterTracklist(in: json, videoId: videoId) {
            return chapters
        }
        return MixDescriptionParser.tracklist(
            description: Self.descriptionText(in: json),
            videoTitle: Self.videoTitle(in: json),
            videoId: videoId
        )
    }

    nonisolated private static func chapterTracklist(in json: JSON, videoId: String) -> MixTracklist? {
        var raw: [(startTime: TimeInterval, title: String)] = []
        for item in json.all("macroMarkersListItemRenderer") {
            guard let title = item["title"].text ?? item["title"].string,
                  !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            guard let startTime = item["onTap", "watchEndpoint", "startTimeSeconds"].double
                ?? item["navigationEndpoint", "watchEndpoint", "startTimeSeconds"].double
                ?? item["watchEndpoint", "startTimeSeconds"].double
                ?? (item["timeDescription"].text ?? item["timeDescription"].string).flatMap(Self.parseTimestamp)
            else { continue }
            raw.append((startTime: startTime, title: title))
        }
        var seen: Set<String> = []
        raw = raw.filter { seen.insert("\($0.startTime)|\($0.title)").inserted }
        raw.sort { $0.startTime < $1.startTime }
        guard raw.count >= MixTracklist.minEntryCount else { return nil }
        let entries = raw.enumerated().map { index, entry in
            MixTrackEntry(
                fromChapterTitle: entry.title,
                startTime: entry.startTime,
                endTime: index + 1 < raw.count ? raw[index + 1].startTime : nil
            )
        }
        let tracklist = MixTracklist(videoId: videoId, entries: entries, source: .chapters)
        return tracklist.entries.count >= MixTracklist.minEntryCount ? tracklist : nil
    }

    nonisolated private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2: return TimeInterval(parts[0] * 60 + parts[1])
        case 3: return TimeInterval(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default: return nil
        }
    }

    nonisolated private static func descriptionText(in json: JSON) -> String? {
        for node in json.all("attributedDescription") {
            if let content = node["content"].string, !content.isEmpty {
                return content
            }
            if let text = node.text, !text.isEmpty {
                return text
            }
            if let text = node.string, !text.isEmpty {
                return text
            }
        }
        var firstCandidate: String?
        for node in json.all("description") {
            let candidate = node["content"].string
                ?? node.text
                ?? node.string
                ?? Self.runsText(in: node)
            guard let candidate, !candidate.isEmpty else { continue }
            if Self.containsTimestamp(candidate) {
                return candidate
            }
            firstCandidate = firstCandidate ?? candidate
        }
        if let firstCandidate {
            return firstCandidate
        }
        if let shortDescription = json["videoDetails", "shortDescription"].string, !shortDescription.isEmpty {
            return shortDescription
        }
        for node in json.all("videoDetails") {
            if let shortDescription = node["shortDescription"].string, !shortDescription.isEmpty {
                return shortDescription
            }
        }
        return nil
    }

    nonisolated private static func runsText(in node: JSON) -> String? {
        if case .array = node {
            let texts = node.array.compactMap { $0["text"].string }
            return texts.isEmpty ? nil : texts.joined()
        }
        return nil
    }

    nonisolated private static func containsTimestamp(_ text: String) -> Bool {
        text.range(of: #"\d+:\d{2}"#, options: .regularExpression) != nil
    }

    nonisolated private static func videoTitle(in json: JSON) -> String? {
        if let title = json["videoDetails", "title"].string, !title.isEmpty {
            return title
        }
        if let title = json["videoDetails", "title"].text, !title.isEmpty {
            return title
        }
        for node in json.all("videoPrimaryInfoRenderer") {
            if let title = node["title"].text ?? node["title"].string, !title.isEmpty {
                return title
            }
        }
        for node in json.all("videoDetails") {
            if let title = node["title"].string ?? node["title"].text, !title.isEmpty {
                return title
            }
        }
        if let title = json["title"].text ?? json["title"].string, !title.isEmpty {
            return title
        }
        return nil
    }
}

extension Task where Success == MixTracklist?, Failure == Never {
    func value(timeout: Duration) async -> MixTracklist? {
        let (stream, continuation) = AsyncStream<MixTracklist?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiter = Task<Void, Never> {
            await continuation.yield(self.value)
        }
        let timer = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: timeout)
            continuation.yield(nil)
        }
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next().flatMap(\.self)
        waiter.cancel()
        timer.cancel()
        continuation.finish()
        return first?.isMix == true ? first : nil
    }
}
