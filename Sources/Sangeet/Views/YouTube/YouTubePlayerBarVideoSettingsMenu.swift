import SwiftUI

struct YouTubePlayerBarVideoSettingsMenu: View {
    @Environment(YouTubePlayerService.self) private var youtubePlayer

    @State private var audioOnlyState = YouTubeAudioOnlyState.shared
    @State private var pipManager = YouTubePiPManager.shared

    var body: some View {
        let media = self.youtubePlayer.options.media
        let isAudioOnly = self.audioOnlyState.isEnabled

        PlayerBarIconMenu(
            accessibilityID: AccessibilityID.YouTubeContent.qualityButton,
            accessibilityLabel: String(localized: "Video settings")
        ) {
            Toggle(isOn: Binding(
                get: { self.audioOnlyState.isEnabled },
                set: { enabled in
                    HapticService.toggle()
                    NativeYouTubePlayer.shared.setAudioOnlyMode(enabled)
                }
            )) {
                Label(String(localized: "Audio-Only Mode"), systemImage: "headphones")
            }

            if self.pipManager.isSupported {
                Button {
                    HapticService.toggle()
                    YouTubePiPManager.shared.togglePictureInPicture()
                } label: {
                    Label(
                        self.pipManager.isActive
                            ? String(localized: "Exit System Picture in Picture")
                            : String(localized: "System Picture in Picture"),
                        systemImage: self.pipManager.isActive ? "pip.exit" : "pip.enter"
                    )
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

            if media.audioTracks.count > 1 || !media.qualityLevels.isEmpty {
                Divider()
            }

            if media.audioTracks.count > 1 {
                Picker(String(localized: "Audio track"), selection: self.audioTrackSelection) {
                    ForEach(media.audioTracks) { track in
                        Text(track.displayName).tag(track.id)
                    }
                }
                .pickerStyle(.menu)
                .disabled(self.youtubePlayer.isShowingAd)
                .accessibilityIdentifier(AccessibilityID.YouTubeContent.audioTrackMenu)
            }

            if !media.qualityLevels.isEmpty {
                Picker(String(localized: "Video quality"), selection: self.qualitySelection) {
                    ForEach(media.qualityLevels, id: \.self) { level in
                        Text(YouTubeQuality.displayName(for: level))
                            .tag(level)
                    }
                }
                .pickerStyle(.inline)
            }
        } icon: {
            Image(systemName: isAudioOnly ? "headphones" : "gearshape")
                .font(.system(size: 16, weight: .regular))
                .frame(width: 16, height: 16)
                .foregroundStyle(isAudioOnly || self.pipManager.isActive ? PackageResourceLookup.brandAccent : .primary)
        }
        .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private var audioTrackSelection: Binding<String> {
        Binding(
            get: { self.youtubePlayer.options.media.activeAudioTrackID ?? "" },
            set: { self.youtubePlayer.selectAudioTrack(id: $0) }
        )
    }

    private var qualitySelection: Binding<String> {
        Binding(
            get: { self.youtubePlayer.options.userPinnedQuality ?? "auto" },
            set: { self.youtubePlayer.options.selectQuality($0) }
        )
    }
}
