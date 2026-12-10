import SwiftUI

struct SongRecognitionSheet: View {
    let client: any YTMusicClientProtocol

    @Environment(\.dismiss) private var dismiss
    @Environment(PlayerService.self) private var playerService
    @State private var recognition = SongRecognitionService()

    var body: some View {
        VStack(spacing: 20) {
            switch self.recognition.state {
            case .idle, .requestingPermission, .listening:
                self.listeningContent
            case let .searchingYouTube(title, artist):
                self.searchingContent(title: title, artist: artist)
            case let .matched(title, artist, song):
                self.matchedContent(title: title, artist: artist, song: song)
            case .noMatch:
                self.statusContent(message: "Couldn't identify a song. Try again in a quieter spot, closer to the music.")
            case let .error(message):
                self.statusContent(message: message)
            }
        }
        .padding(24)
        .frame(width: 360, height: 280)
        .onAppear {
            self.recognition.startListening(client: self.client)
        }
        .onDisappear {
            self.recognition.stop()
        }
    }

    // MARK: - States

    private var listeningContent: some View {
        VStack(spacing: 16) {
            PulsingWaveformIcon()
            Text("Listening for music...", comment: "Shown while song recognition is listening")
                .font(.headline)
            Spacer()
            HStack {
                Spacer()
                Button("Cancel") {
                    self.recognition.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func searchingContent(title: String, artist: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text("Found \"\(title)\" — searching YouTube Music...", comment: "Shown after a song is recognized, while searching YouTube Music")
                .font(.headline)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            Text(artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            HStack {
                Spacer()
                Button("Close") {
                    self.recognition.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func matchedContent(title: String, artist: String, song: Song?) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                if let song {
                    SongThumbnailView(song: song, size: 72, cornerRadius: 8)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                        .frame(width: 72, height: 72)
                        .background(.quaternary, in: .rect(cornerRadius: 8))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(2)
                    Text(artist)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if song == nil {
                        Text("Not found on YouTube Music")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer()
            HStack(spacing: 12) {
                Button("Try Again") {
                    self.recognition.startListening(client: self.client)
                }
                Spacer()
                Button("Close") {
                    self.recognition.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if let song {
                    Button("Play Now") {
                        let playerService = self.playerService
                        let dismiss = self.dismiss
                        Task { @MainActor in
                            await playerService.playWithRadio(song: song, intent: playerService.beginMusicPlaybackIntent())
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func statusContent(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.badge.magnifyingglass")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            HStack(spacing: 12) {
                Button("Try Again") {
                    self.recognition.startListening(client: self.client)
                }
                .keyboardShortcut(.defaultAction)
                Spacer()
                Button("Close") {
                    self.recognition.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }
}

private struct PulsingWaveformIcon: View {
    @State private var isPulsing = false

    var body: some View {
        Image(systemName: "waveform.badge.magnifyingglass")
            .font(.system(size: 48))
            .foregroundStyle(.primary)
            .scaleEffect(self.isPulsing ? 1.12 : 0.92)
            .opacity(self.isPulsing ? 1 : 0.65)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) {
                    self.isPulsing = true
                }
            }
    }
}
