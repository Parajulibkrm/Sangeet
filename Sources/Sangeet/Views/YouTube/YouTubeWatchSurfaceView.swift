import AVFoundation
import AVKit
import SwiftUI

/// The native video surface for Regular YouTube playback: an `NSView`
/// backed by an `AVPlayerLayer` bound to `NativeYouTubePlayer.shared.avPlayer`
/// (zero WebKit). The layer-backed view lets `AVPictureInPictureController`
/// be driven programmatically, while Sangeet renders its own controls.
struct YouTubeWatchSurfaceView: NSViewRepresentable {
    var expectedVideoId: String? = nil

    func makeNSView(context _: Context) -> YouTubeAVPlayerHostView {
        let hostView = YouTubeAVPlayerHostView()
        hostView.videoGravity = self.expectedVideoId == nil ? .resizeAspect : .resizeAspectFill
        hostView.syncPlayer()
        NativeYouTubePlayer.shared.activeSurfaceView = hostView
        YouTubePiPManager.shared.attach(playerLayer: hostView.playerLayer)
        return hostView
    }

    func updateNSView(_ nsView: YouTubeAVPlayerHostView, context _: Context) {
        nsView.syncPlayer()
        let gravity: AVLayerVideoGravity = self.expectedVideoId == nil ? .resizeAspect : .resizeAspectFill
        if nsView.videoGravity != gravity {
            nsView.videoGravity = gravity
        }
        NativeYouTubePlayer.shared.activeSurfaceView = nsView
        YouTubePiPManager.shared.attach(playerLayer: nsView.playerLayer)
    }

    static func dismantleNSView(_ nsView: YouTubeAVPlayerHostView, coordinator _: Coordinator) {
        if NativeYouTubePlayer.shared.activeSurfaceView === nsView {
            NativeYouTubePlayer.shared.activeSurfaceView = nil
        }
        YouTubePiPManager.shared.detach(playerLayer: nsView.playerLayer)
    }
}

final class YouTubeAVPlayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    var videoGravity: AVLayerVideoGravity {
        get { self.playerLayer.videoGravity }
        set { self.playerLayer.videoGravity = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.black.cgColor
        self.playerLayer.player = NativeYouTubePlayer.shared.avPlayer
        self.playerLayer.videoGravity = .resizeAspect
        self.layer?.addSublayer(self.playerLayer)
        YouTubePiPManager.shared.attach(playerLayer: self.playerLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        self.playerLayer.frame = self.bounds
    }

    func syncPlayer() {
        let player = NativeYouTubePlayer.shared.avPlayer
        if self.playerLayer.player !== player {
            self.playerLayer.player = player
            YouTubePiPManager.shared.attach(playerLayer: self.playerLayer)
        }
    }
}

@MainActor
@Observable
final class YouTubePiPManager {
    static let shared = YouTubePiPManager()

    private(set) var isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    private(set) var isActive: Bool = false

    @ObservationIgnored private weak var playerLayer: AVPlayerLayer?
    @ObservationIgnored private var pipController: AVPictureInPictureController?
    @ObservationIgnored private let delegate = YouTubePiPControllerDelegate()

    func attach(playerLayer: AVPlayerLayer) {
        if self.playerLayer === playerLayer {
            _ = self.controller()
            return
        }
        self.playerLayer = playerLayer
        if let pipController, pipController.playerLayer !== playerLayer {
            if pipController.isPictureInPictureActive {
                pipController.stopPictureInPicture()
            }
            self.pipController = nil
            self.isActive = false
        }
        _ = self.controller()
    }

    func detach(playerLayer: AVPlayerLayer) {
        guard self.playerLayer === playerLayer, !self.isActive else { return }
        self.playerLayer = nil
        self.pipController = nil
    }

    func togglePictureInPicture() {
        if self.isActive || self.pipController?.isPictureInPictureActive == true {
            self.stopPictureInPicture()
        } else {
            self.startPictureInPicture()
        }
    }

    func startPictureInPicture() {
        guard self.isSupported, let controller = self.controller() else { return }
        guard let player = self.playerLayer?.player,
              player.currentItem != nil,
              player.currentItem?.status == .readyToPlay,
              !controller.isPictureInPictureActive
        else { return }
        controller.startPictureInPicture()
    }

    func stopPictureInPicture() {
        guard let pipController, pipController.isPictureInPictureActive else {
            self.isActive = false
            return
        }
        pipController.stopPictureInPicture()
    }

    private func controller() -> AVPictureInPictureController? {
        guard self.isSupported, let playerLayer else { return nil }
        if let pipController, pipController.playerLayer === playerLayer {
            return pipController
        }
        guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return nil }
        controller.delegate = self.delegate
        self.pipController = controller
        return controller
    }

    fileprivate func handleWillStart() {
        self.isActive = true
    }

    fileprivate func handleDidStart() {
        self.isActive = true
    }

    fileprivate func handleWillStop() {
        // Keep isActive true until DidStop so the button state stays stable.
    }

    fileprivate func handleDidStop() {
        self.isActive = false
    }

    fileprivate func handleFailedToStart() {
        self.isActive = false
    }
}

/// Nonisolated delegate forwarder: AppKit may call PiP delegate methods off
/// the main actor, so each callback hops to `@MainActor` for the manager.
final class YouTubePiPControllerDelegate: NSObject, AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_: AVPictureInPictureController) {
        Task { @MainActor in YouTubePiPManager.shared.handleWillStart() }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_: AVPictureInPictureController) {
        Task { @MainActor in YouTubePiPManager.shared.handleDidStart() }
    }

    nonisolated func pictureInPictureController(_: AVPictureInPictureController, failedToStartPictureInPictureWithError _: Error) {
        Task { @MainActor in YouTubePiPManager.shared.handleFailedToStart() }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_: AVPictureInPictureController) {
        Task { @MainActor in YouTubePiPManager.shared.handleWillStop() }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_: AVPictureInPictureController) {
        Task { @MainActor in YouTubePiPManager.shared.handleDidStop() }
    }

    nonisolated func pictureInPictureController(_: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // The inline layer stays in the view hierarchy, so there is no
        // user interface to restore when Picture in Picture stops.
        completionHandler(false)
    }
}
