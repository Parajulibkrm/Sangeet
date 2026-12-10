import AppKit
import SwiftUI

struct RecognitionMenuBarView: View {
    let services: AppServices
    let showMainWindow: () -> Void

    private var service = SongRecognitionService.shared
    private var history = SongRecognitionHistory.shared

    var body: some View {
        VStack(spacing: 0) {
            self.topBar
            Divider()
            self.heroSection
                .frame(minHeight: 110, maxHeight: 130)
            Divider()
            self.historySection
        }
        .frame(width: 320, height: 420)
    }

    private var topBar: some View {
        HStack {
            Label("Song Collector", systemImage: "waveform.badge.magnifyingglass")
                .font(.headline)
            Spacer()
            Button("Open Sangeet") {
                self.showMainWindow()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var heroSection: some View {
        VStack(spacing: 10) {
            switch self.service.state {
            case .idle:
                Button {
                    self.service.startListening(client: self.services.client)
                } label: {
                    Label("Identify Song", systemImage: "waveform")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                Text("Listen for music playing nearby")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .requestingPermission:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Requesting microphone access…")
                        .foregroundStyle(.secondary)
                }
            case let .listening(elapsed):
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.15))
                        .frame(width: 56, height: 56)
                        .scaleEffect(1.0 + CGFloat(self.service.inputLevel) * 0.45)
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 48, height: 48)
                        .overlay {
                            Image(systemName: "waveform")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                }
                .animation(.easeOut(duration: 0.12), value: self.service.inputLevel)
                Text("Listening…")
                    .font(.subheadline.weight(.medium))
                ProgressView(value: min(elapsed / 12.0, 1.0))
                    .frame(width: 180)
                Button("Stop") {
                    self.service.stop()
                }
                .controlSize(.small)
            case .identifying:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Identifying song…")
                        .foregroundStyle(.secondary)
                }
                Button("Cancel") {
                    self.service.stop()
                }
                .controlSize(.small)
            case let .searchingYouTube(title, artist):
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Found \(title) — \(artist)")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
            case let .matched(title, artist, song):
                self.matchedCard(title: title, artist: artist, song: song)
            case .noMatch:
                Text("No match found")
                    .font(.subheadline.weight(.medium))
                Button("Try Again") {
                    self.service.startListening(client: self.services.client)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            case let .error(message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                Button("Try Again") {
                    self.service.startListening(client: self.services.client)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private func matchedCard(title: String, artist: String, song: Song?) -> some View {
        HStack(spacing: 10) {
            if let song, let url = song.thumbnailURL {
                CachedAsyncImage(url: url, targetSize: CGSize(width: 48, height: 48)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    self.thumbnailPlaceholder
                }
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 6))
            } else {
                self.thumbnailPlaceholder
                    .frame(width: 48, height: 48)
                    .clipShape(.rect(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Play") {
                self.playSong(song: song, fallbackQuery: "\(title) \(artist)")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            Button("Identify Again") {
                self.service.startListening(client: self.services.client)
            }
            .controlSize(.small)
        }
    }

    private var thumbnailPlaceholder: some View {
        Rectangle()
            .fill(.quaternary)
            .overlay {
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
            }
    }

    private var historySection: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Collected Songs (\(self.history.entries.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !self.history.entries.isEmpty {
                    Button("Clear") {
                        self.history.clearAll()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            ScrollView {
                if self.history.entries.isEmpty {
                    Text("Identified songs will be collected here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 24)
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(self.history.entries) { entry in
                            self.entryRow(entry)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func entryRow(_ entry: SongRecognitionHistory.Entry) -> some View {
        Button {
            self.playEntry(entry)
        } label: {
            HStack(spacing: 10) {
                if let url = entry.thumbnailURL {
                    CachedAsyncImage(url: url, targetSize: CGSize(width: 36, height: 36)) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        self.thumbnailPlaceholder
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(.rect(cornerRadius: 6))
                } else {
                    self.thumbnailPlaceholder
                        .frame(width: 36, height: 36)
                        .clipShape(.rect(cornerRadius: 6))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    HStack {
                        Text(entry.artist)
                            .lineLimit(1)
                        Spacer()
                        Text(entry.recognizedAt, style: .relative)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Play in Sangeet") {
                self.playEntry(entry)
            }
            Button("Copy Title & Artist") {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString("\(entry.title) — \(entry.artist)", forType: .string)
            }
            Divider()
            Button("Remove", role: .destructive) {
                self.history.remove(id: entry.id)
            }
        }
    }

    private func playEntry(_ entry: SongRecognitionHistory.Entry) {
        if let videoId = entry.videoId {
            self.services.play(.song(videoId: videoId))
        } else {
            let query = "\(entry.title) \(entry.artist)"
            let services = self.services
            Task {
                guard let response = try? await services.client.search(query, filter: .songs),
                      let song = response.songs.first
                else { return }
                services.play(.song(videoId: song.videoId))
            }
        }
    }

    private func playSong(song: Song?, fallbackQuery: String) {
        if let song {
            self.services.play(.song(videoId: song.videoId))
        } else {
            let services = self.services
            Task {
                guard let response = try? await services.client.search(fallbackQuery, filter: .songs),
                      let found = response.songs.first
                else { return }
                services.play(.song(videoId: found.videoId))
            }
        }
    }
}
