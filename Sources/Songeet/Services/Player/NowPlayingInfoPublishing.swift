import AppKit
import MediaPlayer

struct NativeNowPlayingMetadata: Equatable {
    let title: String
    let artist: String
    let album: String?
    let duration: TimeInterval
    let elapsedTime: TimeInterval
    let isPlaying: Bool
    let artwork: NSImage?
}

@MainActor
protocol NowPlayingInfoPublishing: AnyObject {
    var playbackState: MPNowPlayingPlaybackState { get set }
    var hasNativeClaim: Bool { get }
    func publishNativeClaim(title: String, artist: String)
    func publishFullMetadata(_ metadata: NativeNowPlayingMetadata)
    func clearNowPlayingInfo()
}

private struct SendableImageBox: @unchecked Sendable {
    let image: NSImage
}

private nonisolated func makeNowPlayingArtwork(from image: NSImage) -> MPMediaItemArtwork {
    let size = image.size
    let box = SendableImageBox(image: image)
    return MPMediaItemArtwork(boundsSize: size) { _ in
        box.image
    }
}

extension MPNowPlayingInfoCenter: NowPlayingInfoPublishing {
    static let nativeClaimServiceIdentifier = "com.songeet.app.native-now-playing-claim"

    var hasNativeClaim: Bool {
        self.nowPlayingInfo?[MPNowPlayingInfoPropertyServiceIdentifier] as? String == Self.nativeClaimServiceIdentifier
    }

    func publishNativeClaim(title: String, artist: String) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyServiceIdentifier: Self.nativeClaimServiceIdentifier,
        ]
        if !artist.isEmpty {
            info[MPMediaItemPropertyArtist] = artist
        }
        self.nowPlayingInfo = info
    }

    func publishFullMetadata(_ metadata: NativeNowPlayingMetadata) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metadata.title,
            MPNowPlayingInfoPropertyServiceIdentifier: Self.nativeClaimServiceIdentifier,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: metadata.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, metadata.elapsedTime),
        ]
        if !metadata.artist.isEmpty {
            info[MPMediaItemPropertyArtist] = metadata.artist
        }
        if let album = metadata.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if metadata.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = metadata.duration
        }
        if let artwork = metadata.artwork {
            info[MPMediaItemPropertyArtwork] = makeNowPlayingArtwork(from: artwork)
        }
        self.nowPlayingInfo = info
        self.playbackState = metadata.isPlaying ? .playing : .paused
    }

    func clearNowPlayingInfo() {
        self.nowPlayingInfo = nil
    }
}
