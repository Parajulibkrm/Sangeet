import SwiftUI

struct SongRecognitionSheet: View {
    let client: any YTMusicClientProtocol
    var onSearchQuery: ((String) -> Void)? = nil

    @Environment(PlayerService.self) private var playerService
    @Environment(\.dismiss) private var dismiss
    @State private var service = SongRecognitionService()

    var body: some View {
        VStack(spacing: 20) {
            self.content
            Spacer()
            self.actionBar
        }
        .padding(24)
        .frame(width: 380, height: 280)
        .onAppear {
            self.service.startListening(client: self.client)
        }
        .onDisappear {
            self.service.stop()
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch self.service.state {
        case .idle, .requestingPermission:
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.small)
                Text("Requesting microphone access…")
                    .foregroundStyle(.secondary)
            }
        case let .listening(elapsed):
            VStack(spacing: 16) {
                self.listeningBadge
                Text("Listening for music…")
                    .font(.headline)
                ProgressView(value: min(elapsed / 12.0, 1.0))
                    .frame(width: 220)
            }
        case .identifying:
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text("Identifying song…")
                    .foregroundStyle(.secondary)
            }
        case let .searchingYouTube(title, artist):
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Found \(title) — \(artist)")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("Finding on YouTube Music…")
                    .foregroundStyle(.secondary)
            }
        case let .matched(title, artist, song):
            self.matchedContent(title: title, artist: artist, song: song)
        case .noMatch:
            VStack(spacing: 12) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("No match found")
                    .font(.headline)
                Text("Make sure music is playing audibly near your microphone.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .error(message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var listeningBadge: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.15))
                .frame(width: 72, height: 72)
                .scaleEffect(1.0 + CGFloat(self.service.inputLevel) * 0.45)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 64, height: 64)
                .overlay {
                    Image(systemName: "waveform")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                }
        }
        .animation(.easeOut(duration: 0.12), value: self.service.inputLevel)
    }

    private func matchedContent(title: String, artist: String, song: Song?) -> some View {
        HStack(spacing: 16) {
            if let song {
                SongThumbnailView(song: song, size: 64, cornerRadius: 8)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 24))
                    .foregroundStyle(.secondary)
                    .frame(width: 64, height: 64)
                    .background(.quaternary, in: .rect(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Action bar

    @ViewBuilder
    private var actionBar: some View {
        switch self.service.state {
        case .listening:
            HStack {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        case .identifying, .searchingYouTube:
            HStack {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        case let .matched(title, artist, song):
            HStack(spacing: 12) {
                Button("Try Again") {
                    self.service.startListening(client: self.client)
                }
                Spacer()
                if self.onSearchQuery != nil {
                    Button("Search") {
                        self.onSearchQuery?("\(title) \(artist)")
                        self.dismiss()
                    }
                }
                Button("Close") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if let song {
                    Button("Play Now") {
                        let playerService = self.playerService
                        let dismiss = self.dismiss
                        Task { @MainActor in
                            await playerService.playWithRadio(
                                song: song,
                                intent: playerService.beginMusicPlaybackIntent()
                            )
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        case .noMatch, .error:
            HStack(spacing: 12) {
                Button("Try Again") {
                    self.service.startListening(client: self.client)
                }
                .keyboardShortcut(.defaultAction)
                Spacer()
                Button("Close") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        case .idle, .requestingPermission:
            HStack {
                Spacer()
                Button("Cancel") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
    }
}
