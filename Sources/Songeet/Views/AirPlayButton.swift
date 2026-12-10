import AVKit
import SwiftUI

struct AirPlayButton: View {
    var size: CGFloat = 16

    @Environment(PlayerService.self) private var playerService

    var body: some View {
        NativeAirPlayRoutePicker(player: NativeMusicPlayer.shared.avPlayer, isConnected: self.playerService.isAirPlayConnected)
            .frame(width: max(self.size + 10, 24), height: max(self.size + 10, 24))
            .help(self.playerService.isAirPlayConnected ? String(localized: "AirPlay Connected") : String(localized: "AirPlay"))
            .accessibilityLabel(self.playerService.isAirPlayConnected ? String(localized: "AirPlay Connected") : String(localized: "AirPlay"))
    }
}

private struct NativeAirPlayRoutePicker: NSViewRepresentable {
    let player: AVPlayer
    let isConnected: Bool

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
