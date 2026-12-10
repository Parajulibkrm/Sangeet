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
