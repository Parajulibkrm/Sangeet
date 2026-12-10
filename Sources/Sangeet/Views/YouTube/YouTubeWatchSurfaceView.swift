import AVKit
import SwiftUI

/// The native video surface for Regular YouTube playback: an `AVPlayerView`
/// bound to `NativeYouTubePlayer.shared.avPlayer` (zero WebKit).
struct YouTubeWatchSurfaceView: NSViewRepresentable {
    var expectedVideoId: String? = nil

    func makeNSView(context _: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.player = NativeYouTubePlayer.shared.avPlayer
        playerView.controlsStyle = .none
        playerView.videoGravity = self.expectedVideoId == nil ? .resizeAspect : .resizeAspectFill
        playerView.allowsPictureInPicturePlayback = true
        playerView.wantsLayer = true
        playerView.layer?.backgroundColor = NSColor.black.cgColor
        NativeYouTubePlayer.shared.activeSurfaceView = playerView
        return playerView
    }

    func updateNSView(_ nsView: AVPlayerView, context _: Context) {
        if nsView.player !== NativeYouTubePlayer.shared.avPlayer {
            nsView.player = NativeYouTubePlayer.shared.avPlayer
        }
        let gravity: AVLayerVideoGravity = self.expectedVideoId == nil ? .resizeAspect : .resizeAspectFill
        if nsView.videoGravity != gravity {
            nsView.videoGravity = gravity
        }
        NativeYouTubePlayer.shared.activeSurfaceView = nsView
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator _: Coordinator) {
        if NativeYouTubePlayer.shared.activeSurfaceView === nsView {
            NativeYouTubePlayer.shared.activeSurfaceView = nil
        }
    }
}
