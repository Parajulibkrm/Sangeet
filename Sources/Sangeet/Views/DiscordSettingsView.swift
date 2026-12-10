import Foundation
import SwiftUI

struct DiscordSettingsView: View {
    @State private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss

    private var prefs: DiscordRPCPrefs { self.settings.discordRPCPrefs }

    var body: some View {
        VStack(spacing: 0) {
            self.previewCard
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

            Form {
                Section(String(localized: "Behavior")) {
                    Toggle("Show while Paused", isOn: self.prefsBinding(\.showWhenPaused))
                    Toggle("Hide Song Details", isOn: self.prefsBinding(\.hideDetails))
                }

                Section {
                    Picker("Status Text", selection: self.prefsBinding(\.statusDisplay)) {
                        ForEach(DiscordRPCPrefs.StatusDisplay.allCases) { display in
                            Text(display.displayName).tag(display)
                        }
                    }
                    Picker("Line 1", selection: self.prefsBinding(\.line1)) {
                        ForEach(DiscordRPCPrefs.LineField.allCases) { field in
                            Text(field.displayName).tag(field)
                        }
                    }
                    Picker("Line 2", selection: self.prefsBinding(\.line2)) {
                        ForEach(DiscordRPCPrefs.LineField.allCases) { field in
                            Text(field.displayName).tag(field)
                        }
                    }
                    Picker("Line 3", selection: self.prefsBinding(\.line3)) {
                        ForEach(DiscordRPCPrefs.LineField.allCases) { field in
                            Text(field.displayName).tag(field)
                        }
                    }
                    Toggle("Clickable Song Link", isOn: self.prefsBinding(\.clickableLink))
                } header: {
                    Text("Status & Lines")
                }
                .disabled(self.prefs.hideDetails)

                Section {
                    Toggle("Show Album Artwork", isOn: self.prefsBinding(\.showArtwork))
                    Toggle("Show Progress Bar", isOn: self.prefsBinding(\.showProgress))
                    Toggle("Show \"Listen on YouTube Music\" Button", isOn: self.prefsBinding(\.showListenButton))
                } header: {
                    Text("Card Visuals")
                }
                .disabled(self.prefs.hideDetails)

                Section(String(localized: "Advanced")) {
                    HStack {
                        Text("Custom App Name")
                        Spacer()
                        TextField("Sangeet", text: self.prefsBinding(\.appName))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 230)
                    }
                    HStack {
                        Text("Custom Client ID")
                        Spacer()
                        TextField("Default (built-in)", text: self.prefsBinding(\.customClientID))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 230)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("Reset to Defaults") {
                    self.settings.discordRPCPrefs = .default
                }
                Spacer()
                Button("Done") {
                    self.dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 480, height: 560)
    }

    // MARK: - Binding helper

    private func prefsBinding<Value>(_ keyPath: WritableKeyPath<DiscordRPCPrefs, Value>) -> Binding<Value> {
        Binding(
            get: { self.settings.discordRPCPrefs[keyPath: keyPath] },
            set: { self.settings.discordRPCPrefs[keyPath: keyPath] = $0 }
        )
    }

    // MARK: - Live preview

    private struct PreviewTrack {
        let title: String
        let artist: String
        let album: String
        let artworkURL: URL?
        let progress: TimeInterval
        let duration: TimeInterval
    }

    private var previewTrack: PreviewTrack {
        if let player = PlayerService.shared, player.isPlaying, let track = player.currentTrack {
            return PreviewTrack(
                title: track.title,
                artist: track.artistsDisplay.isEmpty ? "Unknown Artist" : track.artistsDisplay,
                album: track.album?.title ?? "",
                artworkURL: track.thumbnailURL ?? track.fallbackThumbnailURL,
                progress: player.progress,
                duration: player.duration > 0 ? player.duration : (track.duration ?? 225)
            )
        }
        // Clean example song when nothing is playing.
        return PreviewTrack(
            title: "Makhamali",
            artist: "Sujan Chapagain",
            album: "Oonko Sweater",
            artworkURL: nil,
            progress: 72,
            duration: 225
        )
    }

    private var previewHeader: String {
        self.prefs.resolvedAppName.uppercased()
    }

    private var previewLine1: String {
        self.prefs.resolve(self.prefs.line1, title: self.previewTrack.title, artist: self.previewTrack.artist, album: self.previewTrack.album)
    }

    private var previewLine2: String {
        self.prefs.resolve(self.prefs.line2, title: self.previewTrack.title, artist: self.previewTrack.artist, album: self.previewTrack.album)
    }

    private var previewLine3: String {
        self.prefs.resolve(self.prefs.line3, title: self.previewTrack.title, artist: self.previewTrack.artist, album: self.previewTrack.album)
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LISTENING TO \(self.previewHeader)")
                .font(.system(size: 11, weight: .bold))
                .tracking(0.6)
                .foregroundStyle(Color.white.opacity(0.55))

            HStack(alignment: .top, spacing: 12) {
                if self.prefs.showArtwork, !self.prefs.hideDetails {
                    self.previewArtwork
                }

                VStack(alignment: .leading, spacing: 2) {
                    if self.prefs.hideDetails {
                        Text(self.prefs.resolvedAppName)
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                    } else {
                        if !self.previewLine1.isEmpty {
                            Text(self.previewLine1)
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                        }
                        if !self.previewLine2.isEmpty {
                            Text(self.previewLine2)
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.85))
                                .lineLimit(1)
                        }
                        if !self.previewLine3.isEmpty {
                            Text(self.previewLine3)
                                .font(.system(size: 12))
                                .foregroundStyle(Color.white.opacity(0.6))
                                .lineLimit(1)
                        }
                        if self.prefs.showProgress {
                            self.previewProgress
                                .padding(.top, 8)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if self.prefs.showListenButton, !self.prefs.hideDetails {
                Button {
                } label: {
                    Text("Listen on YouTube Music")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color(red: 30.0 / 255.0, green: 31.0 / 255.0, blue: 34.0 / 255.0))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var previewArtwork: some View {
        if let artworkURL = self.previewTrack.artworkURL {
            CachedAsyncImage(url: artworkURL, targetSize: CGSize(width: 128, height: 128)) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                self.appIconPlaceholder
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            self.appIconPlaceholder
        }
    }

    private var appIconPlaceholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.16, green: 0.38, blue: 0.98),
                            Color(red: 0.08, green: 0.22, blue: 0.75)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            Image(systemName: "music.note")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(Color.white)
        }
        .frame(width: 64, height: 64)
    }

    private var previewProgress: some View {
        let duration = self.previewTrack.duration > 0 ? self.previewTrack.duration : 225
        let progress = min(max(self.previewTrack.progress, 0), duration)
        let fraction = duration > 0 ? progress / duration : 0
        return HStack(spacing: 8) {
            Text(Self.formatTime(progress))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.6))
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.25))
                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(0, geometry.size.width * fraction))
                    Circle()
                        .fill(Color.white)
                        .frame(width: 10, height: 10)
                        .offset(x: max(0, geometry.size.width * fraction - 5))
                }
            }
            .frame(height: 10)
            Text(Self.formatTime(duration))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.white.opacity(0.6))
        }
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}
