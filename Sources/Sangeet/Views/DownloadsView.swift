import SwiftUI

struct DownloadsView: View {
    @Environment(TrackDownloadManager.self) private var downloadManager
    @Environment(PlayerService.self) private var playerService
    @State private var navigationPath = NavigationPath()

    private var songs: [Song] {
        self.downloadManager.tracks.map(\.song)
    }

    private var isEmpty: Bool {
        self.downloadManager.tracks.isEmpty && self.downloadManager.activeDownloads.isEmpty
    }

    var body: some View {
        NavigationStack(path: self.$navigationPath) {
            Group {
                if self.isEmpty {
                    ContentUnavailableView(
                        String(localized: "No Offline Downloads"),
                        systemImage: "arrow.down.circle",
                        description: Text(String(localized: "Right-click any song and choose Download for Offline to listen without an internet connection."))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    self.content
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .localizedNavigationTitle("Downloads")
            .playerBarMusicNavigation(path: self.$navigationPath)
        }
        .playerBarMusicNavigation(path: self.$navigationPath)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBar()
                .playerBarMusicNavigation(path: self.$navigationPath)
        }
        .popsNavigationStackOnSidebarReselect(path: self.$navigationPath, for: .downloads)
        .navigationSwipeBack(path: self.$navigationPath)
    }

    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                self.header
                if !self.downloadManager.activeDownloads.isEmpty {
                    self.activeDownloadsSection
                }
                if !self.downloadManager.tracks.isEmpty {
                    self.downloadedSection
                }
            }
            .padding(.vertical, 20)
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            RoundedRectangle(cornerRadius: 8)
                .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 80, height: 80)
                .overlay {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.white)
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Downloads"))
                    .font(.title2)
                    .fontWeight(.bold)
                Text(self.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button {
                        self.playAll()
                    } label: {
                        Label(String(localized: "Play All"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(self.downloadManager.tracks.isEmpty)
                    Button {
                        self.playShuffled()
                    } label: {
                        Label(String(localized: "Shuffle"), systemImage: "shuffle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(self.downloadManager.tracks.isEmpty)
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 16)
    }

    private var subtitle: String {
        let count = self.downloadManager.tracks.count
        let size = Self.byteCount(self.downloadManager.totalDiskBytes)
        let countText = count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
        return "\(countText) · \(size)"
    }

    @ViewBuilder
    private var activeDownloadsSection: some View {
        Text(String(localized: "Downloading"))
            .font(.title3)
            .fontWeight(.semibold)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 8)
        ForEach(self.sortedActiveDownloads, id: \.key) { entry in
            self.activeRow(videoId: entry.key, state: entry.value)
        }
    }

    private var sortedActiveDownloads: [(key: String, value: DownloadState)] {
        self.downloadManager.activeDownloads.sorted { $0.key < $1.key }
    }

    @ViewBuilder
    private func activeRow(videoId: String, state: DownloadState) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(videoId)
                    .font(.system(size: 14))
                    .lineLimit(1)
                self.activeStateDetail(state)
            }
            Spacer()
            Button(role: .destructive) {
                self.downloadManager.cancelDownload(videoId: videoId)
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.plain)
            .help(stateHelp(state))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func activeStateDetail(_ state: DownloadState) -> some View {
        switch state {
        case .queued:
            Text(String(localized: "Queued"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        case let .downloading(progress):
            HStack(spacing: 8) {
                ProgressView(value: progress)
                    .frame(width: 160)
                Text(String(localized: "\(Int(progress * 100))%"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        case let .failed(message):
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }

    private func stateHelp(_ state: DownloadState) -> String {
        if case .failed = state {
            String(localized: "Dismiss")
        } else {
            String(localized: "Cancel Download")
        }
    }

    @ViewBuilder
    private var downloadedSection: some View {
        Text(String(localized: "Downloaded Songs"))
            .font(.title3)
            .fontWeight(.semibold)
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 8)
        ForEach(Array(self.downloadManager.tracks.enumerated()), id: \.element.id) { index, track in
            self.row(track, index: index)
            if index < self.downloadManager.tracks.count - 1 {
                Divider().padding(.leading, 72)
            }
        }
    }

    private func row(_ track: DownloadedTrack, index: Int) -> some View {
        HoverObservingRow { isHovered in
            HStack(spacing: 12) {
                Button {
                    self.play(at: index)
                } label: {
                    HStack(spacing: 12) {
                        SongThumbnailView(song: track.song, size: 44, cornerRadius: 6)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(track.song.title).font(.system(size: 14)).lineLimit(1)
                                if track.song.isExplicit == true {
                                    ExplicitBadge()
                                }
                            }
                            Text(track.song.artistsDisplay).foregroundStyle(.secondary).lineLimit(1)
                            Text(Self.qualityCaption(for: track))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(track.song.durationDisplay).foregroundStyle(.secondary)
                        Image(systemName: "play.circle")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .opacity(isHovered ? 1 : 0.6)
                    }
                    .font(.system(size: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(role: .destructive) {
                    self.downloadManager.removeDownload(videoId: track.song.videoId)
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Remove Download"))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 8)
        }
        .contextMenu {
            SongContextMenu(song: track.song, client: nil)
        }
    }

    private func playAll() {
        let songs = self.songs
        guard !songs.isEmpty else { return }
        Task { await self.playerService.playQueue(songs, startingAt: 0) }
    }

    private func playShuffled() {
        let songs = self.songs.shuffled()
        guard !songs.isEmpty else { return }
        Task { await self.playerService.playQueue(songs, startingAt: 0) }
    }

    private func play(at index: Int) {
        let songs = self.songs
        guard songs.indices.contains(index) else { return }
        Task { await self.playerService.playQueue(songs, startingAt: index) }
    }

    private static func qualityCaption(for track: DownloadedTrack) -> String {
        var parts: [String] = []
        if let codecLabel = track.codecLabel, !codecLabel.isEmpty {
            parts.append(codecLabel)
        }
        if let bitrateKbps = track.bitrateKbps {
            parts.append(String(localized: "\(bitrateKbps) kbps"))
        }
        parts.append(self.byteCount(track.fileSizeBytes))
        return parts.joined(separator: " · ")
    }

    private static func byteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
