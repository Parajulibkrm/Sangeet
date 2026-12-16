import SwiftUI

struct PlayerMoreMenu: View {
    let client: (any YTMusicClientProtocol)?
    var showsGoToArtist = false
    var navigate: ContextMenuNavigate?

    @Environment(PlayerService.self) private var playerService

    var body: some View {
        Menu {
            if let track = self.playerService.currentTrack {
                SongContextMenu(
                    song: track,
                    client: self.client,
                    libraryToggle: SongLibraryToggle(
                        isInLibrary: self.playerService.currentTrackInLibrary,
                        toggle: { self.playerService.library.toggleLibraryStatus() }
                    ),
                    showsGoToArtist: self.showsGoToArtist,
                    showsGoToAlbum: false,
                    navigate: self.navigate
                )
                if let streamQuality = self.playerService.currentStreamDescription {
                    Divider()
                    Button {} label: {
                        Label(streamQuality, systemImage: "waveform")
                    }
                    .disabled(true)
                }
            }
            Divider()
            Button {
                FloatingLyricsWindowController.shared.toggle(playerService: self.playerService)
            } label: {
                Label(
                    FloatingLyricsWindowController.shared.isVisible
                        ? String(localized: "Hide Floating Lyrics")
                        : String(localized: "Floating Lyrics"),
                    systemImage: "captions.bubble"
                )
            }
            Menu(String(localized: "Playback Speed")) {
                let currentRate = SettingsManager.shared.musicPlaybackRate
                let speeds: [(rate: Double, label: String)] = [(0.5, "0.5×"), (0.75, "0.75×"), (1.0, "1.0×"), (1.25, "1.25×"), (1.5, "1.5×"), (2.0, "2.0×")]
                ForEach(speeds, id: \.rate) { speed in
                    Button {
                        SettingsManager.shared.musicPlaybackRate = speed.rate
                    } label: {
                        if abs(currentRate - speed.rate) < 0.001 {
                            Label(speed.label, systemImage: "checkmark")
                        } else {
                            Text(speed.label)
                        }
                    }
                }
            }
            Menu {
                AudioOutputDeviceMenuContent()
            } label: {
                Label(
                    String(localized: "Audio Output"),
                    systemImage: AudioOutputDeviceManager.shared.effectiveDevice?.symbolName ?? "speaker.wave.2"
                )
            }
        } label: {
            PlayerControlLabel(symbol: "ellipsis", size: 12)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "More"))
        .accessibilityLabel(String(localized: "More"))
    }
}
