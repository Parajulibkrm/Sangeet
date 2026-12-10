import SwiftUI

struct PlaybackWindows: ViewModifier {
    let model: MainWindowModel
    let showMainWindow: () -> Void
    let hideMainWindow: () -> Void
    @State private var settings = SettingsManager.shared

    private var services: AppServices {
        self.model.services
    }

    private var player: PlayerService {
        self.services.player
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: self.player.isPlaying) { _, isPlaying in
                guard isPlaying else { return }
                EqualizerService.shared.retryStartIfEnabled()
                self.services.arbiter.musicDidStartPlaying()
            }
            .onChange(of: self.player.showVideo) { _, showVideo in
                if showVideo {
                    VideoWindowController.shared.show(playerService: self.player, webKitManager: .shared, authService: self.services.auth)
                } else {
                    VideoWindowController.shared.close()
                }
            }
            .onChange(of: self.player.isMiniPlayerVisible) { self.miniPlayerVisibilityChanged($1) }
            .onChange(of: self.player.miniPlayerPanel) { MiniPlayerWindowController.shared.syncWindowState() }
            .onChange(of: self.settings.keepMiniPlayerOnTop) { MiniPlayerWindowController.shared.syncWindowState() }
    }

    private func miniPlayerVisibilityChanged(_ isVisible: Bool) {
        guard isVisible else {
            MiniPlayerWindowController.shared.close()
            if self.player.presentation.consumeMiniPlayerMainWindowRestoreRequest() {
                self.showMainWindow()
            }
            return
        }
        MiniPlayerWindowController.shared.show(
            playerService: self.player,
            client: self.services.client,
            syncedLyricsService: self.services.syncedLyrics,
            authService: self.services.auth
        )
        guard self.player.miniPlayerMode == .switchFromMainWindow else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard self.player.isMiniPlayerVisible, self.player.miniPlayerMode == .switchFromMainWindow else { return }
            self.hideMainWindow()
        }
    }
}
