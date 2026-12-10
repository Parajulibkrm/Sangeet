import Foundation

enum StreamSource: String, Sendable, Equatable, Hashable {
    case visionOS
    case visionOSHLS
    case iosProducer
    case webMusic
    case rssFeed
}

struct PlaybackTrackingURLs: Sendable, Equatable {
    let playbackURL: URL?
    let watchtimeURL: URL?
}

struct ResolvedStream: Sendable, Equatable {
    let videoId: String
    let audioURL: URL
    let videoURL: URL?
    let isHLS: Bool
    let userAgent: String
    let headers: [String: String]
    let durationSeconds: TimeInterval?
    let loudnessDB: Float?
    let source: StreamSource
    let tracking: PlaybackTrackingURLs?
    let hasVideo: Bool
    let title: String?
    let artist: String?
    let thumbnailURL: URL?
    let bitrateKbps: Int?
    let codecLabel: String?

    init(
        videoId: String,
        audioURL: URL,
        videoURL: URL?,
        isHLS: Bool,
        userAgent: String,
        headers: [String: String],
        durationSeconds: TimeInterval?,
        loudnessDB: Float?,
        source: StreamSource,
        tracking: PlaybackTrackingURLs?,
        hasVideo: Bool,
        title: String?,
        artist: String?,
        thumbnailURL: URL?,
        bitrateKbps: Int? = nil,
        codecLabel: String? = nil
    ) {
        self.videoId = videoId
        self.audioURL = audioURL
        self.videoURL = videoURL
        self.isHLS = isHLS
        self.userAgent = userAgent
        self.headers = headers
        self.durationSeconds = durationSeconds
        self.loudnessDB = loudnessDB
        self.source = source
        self.tracking = tracking
        self.hasVideo = hasVideo
        self.title = title
        self.artist = artist
        self.thumbnailURL = thumbnailURL
        self.bitrateKbps = bitrateKbps
        self.codecLabel = codecLabel
    }

    var qualityDescription: String {
        let codec = self.codecLabel ?? (self.isHLS ? "HLS AAC" : "AAC")
        let rate = self.bitrateKbps.map { " \($0) kbps" } ?? ""
        let suffix = switch self.source {
        case .webMusic: " · Premium"
        case .visionOSHLS: " · HLS"
        case .rssFeed: " · Podcast"
        case .visionOS, .iosProducer: ""
        }
        return "\(codec)\(rate)\(suffix)"
    }
}

struct StreamAuthContext: Sendable {
    let cookieHeader: String
    let sapisid: String
    let brandId: String?
}

enum StreamResolutionError: Error, LocalizedError, Sendable {
    case unplayable(status: String, reason: String)
    case noPlayableFormat(videoId: String)
    case network(String)
    case solverUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .unplayable(status, reason):
            reason.isEmpty ? status : "\(status): \(reason)"
        case let .noPlayableFormat(videoId):
            "No playable stream for \(videoId)"
        case let .network(message):
            message
        case let .solverUnavailable(message):
            "Stream challenge solver unavailable: \(message)"
        }
    }
}
