import AVKit
import SwiftUI

struct VideoWebViewContainer: NSViewRepresentable {
    @Environment(WebKitManager.self) private var webKitManager
    @Environment(PlayerService.self) private var playerService
    @Environment(AuthService.self) private var authService

    let videoId: String?

    func makeNSView(context _: Context) -> AVPlayerView {
        let playerView = AVPlayerView()
        playerView.player = NativeMusicPlayer.shared.avPlayer
        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
        playerView.allowsPictureInPicturePlayback = true
        playerView.wantsLayer = true
        playerView.layer?.backgroundColor = NSColor.black.cgColor
        NativeMusicPlayer.shared.setVideoMode(true)
        return playerView
    }

    func updateNSView(_ nsView: AVPlayerView, context _: Context) {
        if nsView.player !== NativeMusicPlayer.shared.avPlayer {
            nsView.player = NativeMusicPlayer.shared.avPlayer
        }
        if !NativeMusicPlayer.shared.isVideoMode {
            NativeMusicPlayer.shared.setVideoMode(true)
        }
    }
}
