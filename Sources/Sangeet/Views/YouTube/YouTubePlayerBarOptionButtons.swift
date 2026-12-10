import AVKit
import SwiftUI

struct YouTubePlayerBarOptionButtons: View {
    let showsWatchLater: Bool
    let showsFloatOnTop: Bool

    @Environment(YouTubePlayerService.self) private var youtubePlayer

    @State private var settings = SettingsManager.shared
    @State private var pipManager = YouTubePiPManager.shared
    @State private var audioOnlyState = YouTubeAudioOnlyState.shared

    var body: some View {
        HStack(spacing: 6) {
            if self.isVisible(.fullView) {
                self.fullViewButton
            }
            if self.showsWatchLater {
                self.watchLaterButton
            }
            if self.isVisible(.airPlay) {
                self.airPlayButton
            }
            if self.isVisible(.captions) {
                YouTubePlayerBarCaptionsMenu()
            }
            if self.isVisible(.playbackSpeed) {
                YouTubePlayerBarPlaybackRateMenu()
            }
            if self.isVisible(.videoSettings) {
                YouTubePlayerBarVideoSettingsMenu()
            }
            self.audioOnlyButton
            if self.pipManager.isSupported {
                self.nativePictureInPictureButton
            }
            if self.showsFloatOnTop {
                YouTubePlayerBarFloatOnTopButton()
            }
            if self.isVisible(.pictureInPicture) {
                self.pictureInPictureButton
            }
        }
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }

    private func isVisible(_ control: YouTubePlayerBarControl) -> Bool {
        !self.settings.hiddenYouTubePlayerBarControls.contains(control)
    }

    private var fullViewButton: some View {
        PlayerBarIconButton(
            action: {
                HapticService.toggle()
                YouTubeVideoWindowController.shared.toggleFullView(for: self.youtubePlayer)
            },
            accessibilityID: AccessibilityID.YouTubeContent.watchFullView,
            accessibilityLabel: self.youtubePlayer.isWindowFullscreen
                ? String(localized: "Exit full view")
                : String(localized: "Full view"),
            icon: {
                Image(
                    systemName: self.youtubePlayer.isWindowFullscreen
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right"
                )
                .font(.system(size: 15, weight: .regular))
                .frame(width: 16, height: 16)
                .foregroundStyle(.primary)
            }
        )
        .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private var watchLaterButton: some View {
        PlayerBarIconButton(
            action: {
                Task {
                    await self.youtubePlayer.options.toggleWatchLater()
                }
            },
            isSelected: self.youtubePlayer.options.isInWatchLater,
            accessibilityID: AccessibilityID.YouTubeContent.watchLaterButton,
            accessibilityLabel: String(localized: "Add to Watch Later"),
            icon: {
                Image(systemName: self.youtubePlayer.options.isInWatchLater ? "clock.fill" : "clock")
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 16, height: 16)
                    .foregroundStyle(self.youtubePlayer.options.isInWatchLater ? PackageResourceLookup.brandAccent : .primary)
                    .contentTransition(.symbolEffect(.replace))
            }
        )
        .symbolEffect(.bounce, value: self.youtubePlayer.options.isInWatchLater)
        .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private var airPlayButton: some View {
        NativeYouTubeAirPlayRoutePicker(player: NativeYouTubePlayer.shared.avPlayer)
            .frame(width: 24, height: 24)
            .help(String(localized: "AirPlay"))
            .accessibilityLabel(String(localized: "AirPlay"))
            .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private var audioOnlyButton: some View {
        let isAudioOnly = self.audioOnlyState.isEnabled
        return PlayerBarIconButton(
            action: {
                HapticService.toggle()
                NativeYouTubePlayer.shared.setAudioOnlyMode(!isAudioOnly)
            },
            isSelected: isAudioOnly,
            accessibilityID: "youtubeContent.audioOnlyButton",
            accessibilityLabel: isAudioOnly
                ? String(localized: "Exit Audio-Only Mode")
                : String(localized: "Audio-Only Mode")
        ) {
            Image(systemName: isAudioOnly ? "headphones.circle.fill" : "headphones")
                .font(.system(size: 15, weight: .regular))
                .frame(width: 16, height: 16)
                .foregroundStyle(isAudioOnly ? PackageResourceLookup.brandAccent : .primary)
        }
        .help(isAudioOnly ? String(localized: "Audio-Only Mode (On)") : String(localized: "Audio-Only Mode"))
        .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private var pictureInPictureButton: some View {
        let isFloating = self.youtubePlayer.surfaceLocation == .floating
        return PlayerBarIconButton(
            action: self.togglePictureInPicture,
            isSelected: isFloating,
            accessibilityID: AccessibilityID.YouTubeContent.watchPictureInPicture,
            accessibilityLabel: isFloating
                ? String(localized: "Pop video back into Kaset")
                : String(localized: "Picture in Picture")
        ) {
            Image(systemName: isFloating ? "pip.exit" : "pip.enter")
                .font(.system(size: 15, weight: .regular))
                .frame(width: 13, height: 14)
                .foregroundStyle(isFloating ? PackageResourceLookup.brandAccent : .primary)
                .contentTransition(.symbolEffect(.replace))
        }
        .disabled(self.youtubePlayer.currentVideo == nil || self.youtubePlayer.isWindowFullscreen)
    }

    private var nativePictureInPictureButton: some View {
        PlayerBarIconButton(
            action: {
                HapticService.toggle()
                YouTubePiPManager.shared.togglePictureInPicture()
            },
            isSelected: self.pipManager.isActive,
            accessibilityLabel: String(localized: "Picture in Picture")
        ) {
            Image(systemName: self.pipManager.isActive ? "pip.exit" : "pip.enter")
                .font(.system(size: 15, weight: .regular))
                .frame(width: 13, height: 14)
                .foregroundStyle(self.pipManager.isActive ? PackageResourceLookup.brandAccent : .primary)
                .contentTransition(.symbolEffect(.replace))
        }
        .help(String(localized: "Picture in Picture"))
        .accessibilityLabel(String(localized: "Picture in Picture"))
        .disabled(self.youtubePlayer.currentVideo == nil)
    }

    private func togglePictureInPicture() {
        guard !self.youtubePlayer.isWindowFullscreen else { return }
        HapticService.toggle()
        if self.youtubePlayer.surfaceLocation == .floating {
            self.youtubePlayer.requestPopIn()
        } else {
            self.youtubePlayer.popOutToWindow()
        }
    }
}

private struct NativeYouTubeAirPlayRoutePicker: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context _: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.player = self.player
        picker.isRoutePickerButtonBordered = false
        picker.setRoutePickerButtonColor(.labelColor, for: .normal)
        picker.setRoutePickerButtonColor(.controlAccentColor, for: .active)
        picker.setRoutePickerButtonColor(.controlAccentColor, for: .activeHighlighted)
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context _: Context) {
        if nsView.player !== self.player {
            nsView.player = self.player
        }
    }
}
