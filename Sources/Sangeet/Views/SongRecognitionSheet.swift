import AppKit
import SwiftUI

struct SongRecognitionSheet: View {
    let client: any YTMusicClientProtocol
    var onSearchQuery: ((String) -> Void)? = nil

    @Environment(PlayerService.self) private var playerService
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SettingsManager.shared
    @State private var savedCurrentMatch = false
    private var service = SongRecognitionService.shared

    var body: some View {
        VStack(spacing: 0) {
            self.topBar
            Spacer(minLength: 8)
            self.content
            Spacer(minLength: 8)
            self.actionBar
        }
        .padding(20)
        .frame(width: 400, height: 350)
        .onAppear {
            self.service.startListening(client: self.client)
        }
        .onDisappear {
            self.service.stop()
        }
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Picker("Audio Source", selection: self.$settings.recognitionAudioSource) {
                ForEach(SongRecognitionService.CaptureSource.allCases) { source in
                    Label(source.displayName, systemImage: source.symbolName)
                        .tag(source)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .disabled(self.service.isActive)
            Spacer()
            Button {
                self.settings.recognitionAutoPlay.toggle()
            } label: {
                Image(systemName: self.settings.recognitionAutoPlay ? "play.circle.fill" : "play.circle")
                    .font(.system(size: 19))
                    .foregroundStyle(self.settings.recognitionAutoPlay ? PackageResourceLookup.brandAccent : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help("Auto-play identified song")
            .accessibilityLabel("Auto-play identified song")
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch self.service.state {
        case .idle, .requestingPermission:
            VStack(spacing: 10) {
                RecognitionSonarView(
                    isListening: false,
                    isBusy: true,
                    progress: 0,
                    inputLevel: self.service.inputLevel,
                    levelHistory: self.service.levelHistory,
                    sourceSymbol: self.service.activeSource.symbolName,
                    size: 84,
                )
                Text("Requesting permission…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        case let .listening(elapsed):
            VStack(spacing: 10) {
                RecognitionSonarView(
                    isListening: true,
                    isBusy: false,
                    progress: min(max(elapsed / 12.0, 0.0), 1.0),
                    inputLevel: self.service.inputLevel,
                    levelHistory: self.service.levelHistory,
                    sourceSymbol: self.service.activeSource.symbolName,
                    size: 84,
                )
                Text("Listening via \(self.service.activeSource.longDisplayName)…")
                    .font(.headline)
                Text(self.service.activeSource == .systemAudio
                    ? "Captures audio playing on your Mac"
                    : "Listens via your microphone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .identifying:
            VStack(spacing: 10) {
                RecognitionSonarView(
                    isListening: false,
                    isBusy: true,
                    progress: 0,
                    inputLevel: self.service.inputLevel,
                    levelHistory: self.service.levelHistory,
                    sourceSymbol: self.service.activeSource.symbolName,
                    size: 84,
                )
                Text("Identifying song…")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        case let .searchingYouTube(title, artist):
            VStack(spacing: 10) {
                RecognitionSonarView(
                    isListening: false,
                    isBusy: true,
                    progress: 0,
                    inputLevel: self.service.inputLevel,
                    levelHistory: self.service.levelHistory,
                    sourceSymbol: self.service.activeSource.symbolName,
                    size: 84,
                )
                Text("Found \(title) — \(artist)")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("Finding on YouTube Music…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        case let .matched(title, artist, song):
            self.matchedContent(title: title, artist: artist, song: song)
        case .noMatch:
            VStack(spacing: 10) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 38))
                    .foregroundStyle(.secondary)
                Text("No match found")
                    .font(.headline)
                Text(self.service.activeSource == .systemAudio
                    ? "Make sure audio is playing on your Mac."
                    : "Make sure music is playing audibly near your microphone.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case let .error(message):
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
                if self.service.isPermissionError {
                    Button("Open Privacy Settings") {
                        self.openPrivacySettings()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func matchedContent(title: String, artist: String, song: Song?) -> some View {
        ZStack {
            if let url = song?.thumbnailURL {
                CachedAsyncImage(url: url, targetSize: CGSize(width: 360, height: 160)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .blur(radius: 30)
                .opacity(0.32)
                .clipped()
            }
            VStack(spacing: 14) {
                HStack(spacing: 14) {
                    if let song {
                        SongThumbnailView(song: song, size: 72, cornerRadius: 10)
                            .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                    } else {
                        ZStack {
                            LinearGradient(
                                colors: [PackageResourceLookup.brandAccent, PackageResourceLookup.brandAccent.opacity(0.72)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing,
                            )
                            Image(systemName: "music.note")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 72, height: 72)
                        .clipShape(.rect(cornerRadius: 10))
                        .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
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
                        if let engine = self.service.lastMatchEngine {
                            Text(engine.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(PackageResourceLookup.brandAccent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(PackageResourceLookup.brandAccent.opacity(0.14), in: Capsule())
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 8) {
                    if let song {
                        Button {
                            self.playNow(song)
                        } label: {
                            Label("Play Now", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(PackageResourceLookup.brandAccent)
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                        Button {
                            self.playerService.queueEditor.insertNextInQueue([song])
                        } label: {
                            Label("Play Next", systemImage: "text.badge.plus")
                        }
                        .controlSize(.small)
                    }
                    Button {
                        SongRecognitionHistory.shared.record(title: title, artist: artist, song: song)
                        self.savedCurrentMatch = true
                    } label: {
                        Label(self.savedCurrentMatch ? "Saved" : "Save", systemImage: self.savedCurrentMatch ? "bookmark.fill" : "bookmark")
                    }
                    .controlSize(.small)
                    .disabled(self.savedCurrentMatch)
                    if self.onSearchQuery != nil {
                        Button("Search") {
                            self.onSearchQuery?("\(title) \(artist)")
                            self.dismiss()
                        }
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
        }
        .clipShape(.rect(cornerRadius: 14))
    }

    // MARK: - Action bar

    @ViewBuilder
    private var actionBar: some View {
        switch self.service.state {
        case .matched:
            HStack(spacing: 12) {
                Button("Try Again") {
                    self.service.startListening(client: self.client)
                }
                Spacer()
                Button("Close") {
                    self.service.stop()
                    self.dismiss()
                }
                .keyboardShortcut(.cancelAction)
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
        case .idle, .requestingPermission, .listening, .identifying, .searchingYouTube:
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

    // MARK: - Actions

    private func playNow(_ song: Song) {
        let playerService = self.playerService
        let dismiss = self.dismiss
        Task { @MainActor in
            await playerService.playWithRadio(
                song: song,
                intent: playerService.beginMusicPlaybackIntent(),
            )
            dismiss()
        }
    }

    private func openPrivacySettings() {
        let urlString = self.service.activeSource == .systemAudio
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
