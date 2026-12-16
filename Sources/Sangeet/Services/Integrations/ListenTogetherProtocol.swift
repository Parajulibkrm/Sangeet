import Foundation

enum ListenTogetherConstants {
    static let defaultServerURL = "wss://ytm-rs-jam.grapedjuice.workers.dev"
    static let alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
    static let codeLength = 6
    static let maxMembers = 16
    static let maxDriftSeconds: TimeInterval = 0.6
    static let tickIntervalSeconds: TimeInterval = 15.0
    static let queueBeforeWindow = 20
    static let queueAfterWindow = 100
    static let guestWaitingCap = 5

    nonisolated static func shareLink(for code: String) -> String {
        "https://sangeet.bikram.io/jam/?c=\(code)"
    }

    nonisolated static func generateCode() -> String {
        var generator = SystemRandomNumberGenerator()
        let characters = Array(alphabet)
        return (0 ..< codeLength)
            .map { _ in characters[Int.random(in: 0 ..< characters.count, using: &generator)] }
            .map(String.init)
            .joined()
    }

    nonisolated static func normalizeCode(_ raw: String) -> String? {
        var candidate = raw

        if raw.contains("://") || raw.contains("?c=") || raw.contains("&c=") {
            if let components = URLComponents(string: raw),
               let value = components.queryItems?.first(where: { $0.name == "c" })?.value
            {
                candidate = value
            } else if let range = raw.range(of: "?c=") ?? raw.range(of: "&c=") {
                let start = range.upperBound
                let end = raw[start...].firstIndex(where: { $0 == "&" || $0 == "#" }) ?? raw.endIndex
                candidate = String(raw[start ..< end]).removingPercentEncoding ?? String(raw[start ..< end])
            }
        }

        let cleaned = candidate
            .filter { !$0.isWhitespace && $0 != "-" }
            .uppercased()

        var key = cleaned
        if cleaned.count == codeLength + 2 {
            guard cleaned.hasPrefix("JM") else { return nil }
            key = String(cleaned.dropFirst(2))
        }

        guard key.count == codeLength,
              key.allSatisfy({ alphabet.contains($0) })
        else { return nil }
        return key
    }

    nonisolated static func formatCode(_ code: String) -> String {
        guard code.count == codeLength else { return code }
        let middle = code.index(code.startIndex, offsetBy: codeLength / 2)
        return "\(code[..<middle])-\(code[middle...])"
    }

    nonisolated static func isValidVideoID(_ id: String) -> Bool {
        guard id.utf8.count == 11 else { return false }
        return id.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || byte == 45
                || byte == 95
        }
    }

    nonisolated static func isValidYouTubeImageURL(_ url: String) -> Bool {
        guard url.hasPrefix("https://") else { return false }
        let rest = url.dropFirst("https://".count)
        let host = rest.prefix(while: { $0 != "/" && $0 != "?" && $0 != "#" })
        guard host.utf8.allSatisfy({ byte in
            (byte >= 48 && byte <= 57)
                || (byte >= 65 && byte <= 90)
                || (byte >= 97 && byte <= 122)
                || byte == 46
                || byte == 45
        }) else { return false }

        let hostString = String(host)
        return ["ytimg.com", "googleusercontent.com", "ggpht.com"].contains { domain in
            hostString == domain || hostString.hasSuffix("." + domain)
        }
    }
}

enum JamQueueOrder: String, CaseIterable, Identifiable, Sendable {
    case added = "added"
    case byListener = "byListener"

    var id: String { self.rawValue }

    var displayName: String {
        switch self {
        case .added: "As Added"
        case .byListener: "By Listener"
        }
    }

    nonisolated static func byListenerOrder(owners: [String?], listeners: [String], after: String?) -> [Int] {
        var left: [String] = []
        for owner in owners {
            if let owner, !listeners.contains(owner) {
                left.append(owner)
            }
        }
        if let after, !listeners.contains(after) {
            left.append(after)
        }
        left = Array(Set(left)).sorted()

        var turns = listeners + left
        if let after,
           let position = turns.firstIndex(of: after),
           !turns.isEmpty
        {
            let shift = (position + 1) % turns.count
            if shift > 0 {
                turns = Array(turns[shift...]) + Array(turns[..<shift])
            }
        }

        var buckets: [[Int]] = Array(repeating: [], count: turns.count)
        var heads: [Int] = Array(repeating: 0, count: turns.count)
        var unowned: [Int] = []

        for (index, owner) in owners.enumerated() {
            if let owner, let turn = turns.firstIndex(of: owner) {
                buckets[turn].append(index)
            } else {
                unowned.append(index)
            }
        }

        var result: [Int] = []
        result.reserveCapacity(owners.count)
        let ownedCount = owners.count - unowned.count
        while result.count < ownedCount {
            var progressed = false
            for turn in buckets.indices where heads[turn] < buckets[turn].count {
                result.append(buckets[turn][heads[turn]])
                heads[turn] += 1
                progressed = true
            }
            if !progressed { break }
        }
        result.append(contentsOf: unowned)
        return result
    }
}

struct JamThumb: Codable, Equatable, Hashable, Sendable {
    let url: String
    let width: UInt32
    let height: UInt32
}

struct JamLink: Codable, Equatable, Hashable, Sendable {
    let name: String
    let id: String?

    init(name: String, id: String? = nil) {
        self.name = name
        self.id = id
    }
}

struct JamTrack: Codable, Equatable, Hashable, Sendable {
    var id: String
    var title: String
    var artists: [JamLink]
    var album: JamLink?
    var duration: UInt32?
    var thumbs: [JamThumb]
    var trackNr: UInt16?
    var plays: UInt64?
    var musicVideo: Bool = false
    var video: Bool = false
    var explicit: Bool = false
    var standsFor: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case artists
        case album
        case duration
        case thumbs
        case trackNr = "track_nr"
        case plays
        case musicVideo = "music_video"
        case video
        case explicit
        case standsFor = "stands_for"
    }

    init(
        id: String,
        title: String,
        artists: [JamLink] = [],
        album: JamLink? = nil,
        duration: UInt32? = nil,
        thumbs: [JamThumb] = [],
        trackNr: UInt16? = nil,
        plays: UInt64? = nil,
        musicVideo: Bool = false,
        video: Bool = false,
        explicit: Bool = false,
        standsFor: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artists = artists
        self.album = album
        self.duration = duration
        self.thumbs = thumbs
        self.trackNr = trackNr
        self.plays = plays
        self.musicVideo = musicVideo
        self.video = video
        self.explicit = explicit
        self.standsFor = standsFor
    }

    init(song: Song) {
        self.id = song.videoId
        self.title = song.title
        self.artists = song.artists.map { JamLink(name: $0.name, id: $0.id) }
        self.album = song.album.map { JamLink(name: $0.title, id: $0.id) }
        if let duration = song.duration {
            self.duration = UInt32(min(max(duration.rounded(), 0), Double(UInt32.max)))
        } else {
            self.duration = nil
        }
        if let thumbnailURL = song.thumbnailURL {
            let urlString = thumbnailURL.absoluteString
            self.thumbs = ListenTogetherConstants.isValidYouTubeImageURL(urlString)
                ? [JamThumb(url: urlString, width: 0, height: 0)]
                : []
        } else {
            self.thumbs = []
        }
        self.trackNr = nil
        self.plays = nil
        self.musicVideo = false
        self.video = false
        self.explicit = song.isExplicit ?? false
        self.standsFor = nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.artists = try container.decodeIfPresent([JamLink].self, forKey: .artists) ?? []
        self.album = try container.decodeIfPresent(JamLink.self, forKey: .album)
        self.duration = try container.decodeIfPresent(UInt32.self, forKey: .duration)
        self.thumbs = try container.decodeIfPresent([JamThumb].self, forKey: .thumbs) ?? []
        self.trackNr = try container.decodeIfPresent(UInt16.self, forKey: .trackNr)
        self.plays = try container.decodeIfPresent(UInt64.self, forKey: .plays)
        self.musicVideo = try container.decodeIfPresent(Bool.self, forKey: .musicVideo) ?? false
        self.video = try container.decodeIfPresent(Bool.self, forKey: .video) ?? false
        self.explicit = try container.decodeIfPresent(Bool.self, forKey: .explicit) ?? false
        self.standsFor = try container.decodeIfPresent(String.self, forKey: .standsFor)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.id, forKey: .id)
        try container.encode(self.title, forKey: .title)
        try container.encode(self.artists, forKey: .artists)
        try container.encodeIfPresent(self.album, forKey: .album)
        try container.encodeIfPresent(self.duration, forKey: .duration)
        try container.encode(self.thumbs, forKey: .thumbs)
        try container.encodeIfPresent(self.trackNr, forKey: .trackNr)
        try container.encodeIfPresent(self.plays, forKey: .plays)
        if self.musicVideo {
            try container.encode(true, forKey: .musicVideo)
        }
        if self.video {
            try container.encode(true, forKey: .video)
        }
        if self.explicit {
            try container.encode(true, forKey: .explicit)
        }
        try container.encodeIfPresent(self.standsFor, forKey: .standsFor)
    }

    func toSong() -> Song {
        let bestThumb = self.thumbs.max { ($0.width, $0.height) < ($1.width, $1.height) }
        let thumbnailURL = bestThumb.flatMap { URL(string: $0.url) }
        let artistList: [Artist] = self.artists.map { link in
            if let id = link.id {
                return Artist(id: id, name: link.name, thumbnailURL: nil, subtitle: nil)
            }
            return Artist.inline(name: link.name)
        }
        let albumObject = self.album.map { link in
            Album(
                id: link.id ?? "inline:album:\(link.name)",
                title: link.name,
                artists: nil,
                thumbnailURL: nil,
                year: nil,
                trackCount: nil,
                libraryTargetId: nil
            )
        }
        return Song(
            id: self.id,
            title: self.title,
            artists: artistList,
            album: albumObject,
            duration: self.duration.map { TimeInterval($0) },
            thumbnailURL: thumbnailURL,
            videoId: self.id,
            isPlayable: true,
            hasVideo: (self.video || self.musicVideo) ? true : nil,
            musicVideoType: nil,
            likeStatus: nil,
            isInLibrary: nil,
            feedbackTokens: nil,
            isExplicit: self.explicit ? true : nil,
            playlistSetVideoId: nil,
            audioTrackVideoId: nil
        )
    }

    func sanitized() -> JamTrack? {
        guard ListenTogetherConstants.isValidVideoID(self.id) else { return nil }
        if let standsFor = self.standsFor,
           !ListenTogetherConstants.isValidVideoID(standsFor)
        {
            return nil
        }
        var copy = self
        copy.thumbs = self.thumbs.filter { ListenTogetherConstants.isValidYouTubeImageURL($0.url) }
        return copy
    }
}

struct JamMember: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct JamQueueEntry: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let owner: String
    let by: String?
}

struct JamRoomState: Codable, Equatable, Sendable {
    var queue: [JamTrack]
    var index: Int
    var by: [String: String]
    var owner: [String: String]
    var entries: [JamQueueEntry?]
    var vid: String
    var pos: UInt64
    var playing: Bool

    enum CodingKeys: String, CodingKey {
        case queue
        case index
        case by
        case owner
        case entries
        case vid
        case pos
        case playing
    }

    init(
        queue: [JamTrack] = [],
        index: Int = 0,
        by: [String: String] = [:],
        owner: [String: String] = [:],
        entries: [JamQueueEntry?] = [],
        vid: String = "",
        pos: UInt64 = 0,
        playing: Bool = false
    ) {
        self.queue = queue
        self.index = index
        self.by = by
        self.owner = owner
        self.entries = entries
        self.vid = vid
        self.pos = pos
        self.playing = playing
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.queue = try container.decodeIfPresent([JamTrack].self, forKey: .queue) ?? []
        self.index = try container.decodeIfPresent(Int.self, forKey: .index) ?? 0
        self.by = try container.decodeIfPresent([String: String].self, forKey: .by) ?? [:]
        self.owner = try container.decodeIfPresent([String: String].self, forKey: .owner) ?? [:]
        self.entries = try container.decodeIfPresent([JamQueueEntry?].self, forKey: .entries) ?? []
        self.vid = try container.decodeIfPresent(String.self, forKey: .vid) ?? ""
        self.pos = try container.decodeIfPresent(UInt64.self, forKey: .pos) ?? 0
        self.playing = try container.decodeIfPresent(Bool.self, forKey: .playing) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.queue, forKey: .queue)
        try container.encode(self.index, forKey: .index)
        try container.encode(self.by, forKey: .by)
        try container.encode(self.owner, forKey: .owner)
        if !self.entries.isEmpty {
            try container.encode(self.entries, forKey: .entries)
        }
        try container.encode(self.vid, forKey: .vid)
        try container.encode(self.pos, forKey: .pos)
        try container.encode(self.playing, forKey: .playing)
    }

    func sanitized() -> JamRoomState? {
        if !self.vid.isEmpty && !ListenTogetherConstants.isValidVideoID(self.vid) {
            return nil
        }
        var sanitizedQueue: [JamTrack] = []
        sanitizedQueue.reserveCapacity(self.queue.count)
        for track in self.queue {
            guard let sanitizedTrack = track.sanitized() else { return nil }
            sanitizedQueue.append(sanitizedTrack)
        }
        if !self.entries.isEmpty {
            guard self.entries.count == sanitizedQueue.count else { return nil }
            var seen: Set<String> = []
            for entry in self.entries {
                if let entry {
                    guard !entry.id.isEmpty, seen.insert(entry.id).inserted else { return nil }
                }
            }
        }
        var copy = self
        copy.queue = sanitizedQueue
        return copy
    }
}

struct JamTick: Codable, Equatable, Sendable {
    let vid: String
    let pos: UInt64
    let playing: Bool

    nonisolated func position(since receivedAt: Date, now: Date = Date()) -> TimeInterval {
        Double(self.pos) / 1000.0 + (self.playing ? max(0, now.timeIntervalSince(receivedAt)) : 0)
    }
}

enum JamCommand: Codable, Equatable, Sendable {
    case add(track: JamTrack)
    case next(track: JamTrack)
    case toggle
    case skip
    case prev
    case seek(pos: UInt64)
    case jump(index: Int)

    var isControl: Bool {
        switch self {
        case .add, .next: false
        case .toggle, .skip, .prev, .seek, .jump: true
        }
    }

    private enum Tag: String, Codable, Sendable {
        case add
        case next
        case toggle
        case skip
        case prev
        case seek
        case jump
    }

    private enum CodingKeys: String, CodingKey {
        case k
        case track
        case pos
        case index
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Tag.self, forKey: .k) {
        case .add:
            self = .add(track: try container.decode(JamTrack.self, forKey: .track))
        case .next:
            self = .next(track: try container.decode(JamTrack.self, forKey: .track))
        case .toggle:
            self = .toggle
        case .skip:
            self = .skip
        case .prev:
            self = .prev
        case .seek:
            self = .seek(pos: try container.decode(UInt64.self, forKey: .pos))
        case .jump:
            self = .jump(index: try container.decode(Int.self, forKey: .index))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .add(track):
            try container.encode(Tag.add, forKey: .k)
            try container.encode(track, forKey: .track)
        case let .next(track):
            try container.encode(Tag.next, forKey: .k)
            try container.encode(track, forKey: .track)
        case .toggle:
            try container.encode(Tag.toggle, forKey: .k)
        case .skip:
            try container.encode(Tag.skip, forKey: .k)
        case .prev:
            try container.encode(Tag.prev, forKey: .k)
        case let .seek(pos):
            try container.encode(Tag.seek, forKey: .k)
            try container.encode(pos, forKey: .pos)
        case let .jump(index):
            try container.encode(Tag.jump, forKey: .k)
            try container.encode(index, forKey: .index)
        }
    }
}

enum JamServerMessage: Sendable {
    case welcome(
        you: String,
        host: String,
        control: Bool,
        queue: Bool,
        members: [JamMember],
        state: (JamRoomState, Int64)?,
        tick: (JamTick, Int64)?,
        now: Int64
    )
    case members(host: String, members: [JamMember])
    case control(on: Bool, queue: Bool)
    case state(JamRoomState, ts: Int64)
    case tick(JamTick, ts: Int64)
    case req(from: String, name: String, cmd: JamCommand)
    case pong(clientMs: Int64, serverMs: Int64)
    case error(code: String, message: String?)
    case ended

    nonisolated static func decode(from text: String) -> JamServerMessage? {
        guard let data = text.data(using: .utf8),
              let rawObject = try? JSONSerialization.jsonObject(with: data),
              let dictionary = rawObject as? [String: Any],
              let tag = dictionary["t"] as? String
        else { return nil }

        func decoded<T: Decodable>(_ type: T.Type, from object: Any) -> T? {
            guard let objectData = try? JSONSerialization.data(withJSONObject: object),
                  let value = try? JSONDecoder().decode(T.self, from: objectData)
            else { return nil }
            return value
        }

        func int64Value(_ object: [String: Any], _ key: String) -> Int64 {
            (object[key] as? NSNumber)?.int64Value ?? 0
        }

        func boolValue(_ object: [String: Any], _ key: String, default defaultValue: Bool) -> Bool {
            (object[key] as? NSNumber)?.boolValue ?? defaultValue
        }

        switch tag {
        case "welcome":
            guard let you = dictionary["you"] as? String,
                  let host = dictionary["host"] as? String
            else { return nil }
            let members: [JamMember]
            if let membersObject = dictionary["members"] {
                guard let decodedMembers = decoded([JamMember].self, from: membersObject) else { return nil }
                members = decodedMembers
            } else {
                members = []
            }
            var stateTuple: (JamRoomState, Int64)?
            if let stateObject = dictionary["state"], !(stateObject is NSNull) {
                guard let stateDictionary = stateObject as? [String: Any],
                      let state = decoded(JamRoomState.self, from: stateDictionary),
                      let sanitizedState = state.sanitized()
                else { return nil }
                stateTuple = (sanitizedState, int64Value(stateDictionary, "ts"))
            }
            var tickTuple: (JamTick, Int64)?
            if let tickObject = dictionary["tick"], !(tickObject is NSNull) {
                guard let tickDictionary = tickObject as? [String: Any],
                      let tick = decoded(JamTick.self, from: tickDictionary)
                else { return nil }
                tickTuple = (tick, int64Value(tickDictionary, "ts"))
            }
            return .welcome(
                you: you,
                host: host,
                control: boolValue(dictionary, "control", default: false),
                queue: boolValue(dictionary, "queue", default: true),
                members: members,
                state: stateTuple,
                tick: tickTuple,
                now: int64Value(dictionary, "now")
            )
        case "members":
            guard let host = dictionary["host"] as? String,
                  let membersObject = dictionary["members"],
                  let members = decoded([JamMember].self, from: membersObject)
            else { return nil }
            return .members(host: host, members: members)
        case "control":
            return .control(
                on: boolValue(dictionary, "on", default: false),
                queue: boolValue(dictionary, "queue", default: true)
            )
        case "state":
            guard let state = decoded(JamRoomState.self, from: dictionary),
                  let sanitizedState = state.sanitized()
            else { return nil }
            return .state(sanitizedState, ts: int64Value(dictionary, "ts"))
        case "tick":
            guard let tick = decoded(JamTick.self, from: dictionary) else { return nil }
            return .tick(tick, ts: int64Value(dictionary, "ts"))
        case "req":
            guard let from = dictionary["from"] as? String,
                  let name = dictionary["name"] as? String,
                  let commandObject = dictionary["cmd"],
                  let command = decoded(JamCommand.self, from: commandObject)
            else { return nil }
            switch command {
            case .add(track: let track):
                guard let sanitizedTrack = track.sanitized() else { return nil }
                return .req(from: from, name: name, cmd: .add(track: sanitizedTrack))
            case .next(track: let track):
                guard let sanitizedTrack = track.sanitized() else { return nil }
                return .req(from: from, name: name, cmd: .next(track: sanitizedTrack))
            default:
                return .req(from: from, name: name, cmd: command)
            }
        case "pong":
            return .pong(
                clientMs: int64Value(dictionary, "c"),
                serverMs: int64Value(dictionary, "s")
            )
        case "error":
            let code = dictionary["code"] as? String ?? ""
            let message = (dictionary["msg"] as? String) ?? (dictionary["message"] as? String)
            return .error(code: code, message: message)
        case "ended":
            return .ended
        default:
            return nil
        }
    }
}

enum JamClientMessage {
    nonisolated private static func jsonObject<T: Encodable>(from value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    nonisolated private static func jsonString(from object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func encodeState(_ state: JamRoomState) -> String? {
        guard var object = Self.jsonObject(from: state) else { return nil }
        object["t"] = "state"
        if state.entries.isEmpty {
            object["entries"] = nil
        }
        return Self.jsonString(from: object)
    }

    nonisolated static func encodeTick(_ tick: JamTick) -> String? {
        guard var object = Self.jsonObject(from: tick) else { return nil }
        object["t"] = "tick"
        return Self.jsonString(from: object)
    }

    nonisolated static func encodeControl(on: Bool, queue: Bool) -> String? {
        Self.jsonString(from: ["t": "control", "on": on, "queue": queue])
    }

    nonisolated static func encodeRequest(_ cmd: JamCommand) -> String? {
        guard let commandObject = Self.jsonObject(from: cmd) else { return nil }
        return Self.jsonString(from: ["t": "req", "cmd": commandObject])
    }

    nonisolated static func encodePing(clientMs: Int64) -> String? {
        Self.jsonString(from: ["t": "ping", "c": clientMs])
    }

    nonisolated static func encodeEnd() -> String {
        "{\"t\":\"end\"}"
    }

    nonisolated static func encodeBye() -> String {
        "{\"t\":\"bye\"}"
    }
}
