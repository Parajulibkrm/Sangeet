import SwiftUI

struct AudioOutputDeviceMenuContent: View {
    @State private var manager = AudioOutputDeviceManager.shared

    var body: some View {
        Button {
            self.manager.selectDevice(uid: nil)
        } label: {
            if self.manager.selectedDeviceUID == nil {
                Label(self.systemDefaultLabel, systemImage: "checkmark")
            } else {
                Text(self.systemDefaultLabel)
            }
        }

        Divider()

        ForEach(self.manager.devices) { device in
            Button {
                self.manager.selectDevice(uid: device.uid)
            } label: {
                if self.manager.selectedDeviceUID == device.uid {
                    Label(device.name, systemImage: "checkmark")
                } else {
                    Label(device.name, systemImage: device.symbolName)
                }
            }
        }

        Divider()

        Button {
            self.manager.refreshDevices()
        } label: {
            Label(String(localized: "Refresh Devices"), systemImage: "arrow.clockwise")
        }
    }

    private var systemDefaultLabel: String {
        if let defaultName = self.manager.systemDefaultDevice?.name {
            String(localized: "System Default (\(defaultName))")
        } else {
            String(localized: "System Default")
        }
    }
}

struct AudioOutputButton: View {
    @State private var manager = AudioOutputDeviceManager.shared

    var body: some View {
        PlayerBarIconMenu(
            accessibilityID: "playerBar.audioOutputButton",
            accessibilityLabel: String(localized: "Audio Output")
        ) {
            AudioOutputDeviceMenuContent()
        } icon: {
            Image(systemName: self.manager.effectiveDevice?.symbolName ?? "speaker.wave.2")
                .font(.system(size: 14))
                .foregroundStyle(
                    self.manager.isUsingCustomDevice ? PackageResourceLookup.brandAccent : .primary
                )
        }
        .help(self.tooltip)
    }

    private var tooltip: String {
        "Audio Output: \(self.manager.effectiveDevice?.name ?? "System Default")"
    }
}
