import AppKit
import SwiftUI

/// Menu bar "Listen" panel, laid out like a Control Center module stack:
/// glass tiles, system controls, neutral symbols.
struct RecognitionMenuBarView: View {
    let services: AppServices
    let showMainWindow: () -> Void

    @State private var settings = SettingsManager.shared
    @State private var searchQuery = ""
    @State private var hoveredEntryID: UUID?
    @State private var isSavingPlaylist = false
    @State private var playlistSaveConfirmation: String?
    @State private var playlistSaveIsError = false
    @State private var playlistConfirmationTask: Task<Void, Never>?
    @State private var savedCurrentMatch = false
    @State private var userPlaylists: [Playlist] = []
    @State private var loadedPlaylistsForMenu = false
    private var service = SongRecognitionService.shared
    private var history = SongRecognitionHistory.shared

    private static let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        VStack(spacing: 10) {
            self.header
            if let track = self.services.player.currentTrack {
                self.nowPlayingTile(track: track)
            }
            self.identifyTile
            if let playlistSaveConfirmation {
                self.confirmationBanner(playlistSaveConfirmation)
            }
            if !self.history.entries.isEmpty {
                self.collectedTile
            }
        }
        .padding(12)
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Text("Listen")
                .font(.headline)
            Spacer()
            Menu {
                Toggle("Auto-play Identified Song", isOn: self.$settings.recognitionAutoPlay)
                Divider()
                Button("Open Sangeet") {
                    self.showMainWindow()
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Now playing

    private func nowPlayingTile(track: Song) -> some View {
        let player = self.services.player
        let isLiked = player.currentTrackLikeStatus == .like
        return HStack(spacing: 10) {
            SongThumbnailView(song: track, size: 38, cornerRadius: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(track.artistsDisplay)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                Button {
                    player.likeCurrentTrack()
                } label: {
                    Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                }
                .help("Like")
                .accessibilityLabel("Like")
                if self.services.auth.hasPersonalAccount {
                    Menu {
                        if self.userPlaylists.isEmpty {
                            Text("Loading Playlists…")
                        } else {
                            ForEach(self.userPlaylists) { playlist in
                                Button(playlist.title) {
                                    self.addTrack(track, to: playlist)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "text.badge.plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add to Playlist")
                    .onAppear { self.loadPlaylistsIfNeeded() }
                }
                Button {
                    Task { await player.playPause() }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 14)
                }
                .help(player.isPlaying ? "Pause" : "Play")
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Button {
                    Task { await player.next() }
                } label: {
                    Image(systemName: "forward.fill")
                }
                .help("Next")
                .accessibilityLabel("Next")
            }
            .buttonStyle(.plain)
            .font(.system(size: 13))
            .foregroundStyle(.primary)
        }
        .padding(10)
        .compatGlass(in: Self.tileShape)
    }

    // MARK: - Identify

    private var identifyTile: some View {
        VStack(spacing: 12) {
            Picker("Audio Source", selection: self.$settings.recognitionAudioSource) {
                ForEach(SongRecognitionService.CaptureSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(self.service.isActive)

            self.identifyContent
                .frame(maxWidth: .infinity, minHeight: 132)
        }
        .padding(12)
        .compatGlass(in: Self.tileShape)
    }

    @ViewBuilder
    private var identifyContent: some View {
        switch self.service.state {
        case .idle:
            VStack(spacing: 10) {
                Button {
                    self.startListening()
                } label: {
                    Image(systemName: self.settings.recognitionAudioSource.symbolName)
                        .font(.system(size: 24, weight: .medium))
                        .frame(width: 64, height: 64)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .compatGlass(interactive: true, in: Circle())
                .accessibilityLabel("Identify Song")
                Text("Identify Song")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .requestingPermission:
            self.activeStatus("Requesting Permission…", isListening: false, progress: 0)
        case let .listening(elapsed):
            self.activeStatus(
                "Listening…",
                isListening: true,
                progress: min(max(elapsed / 12.0, 0.0), 1.0)
            )
        case .identifying:
            self.activeStatus("Identifying…", isListening: false, progress: 0)
        case let .searchingYouTube(title, _):
            self.activeStatus("Finding \(title)…", isListening: false, progress: 0)
        case let .matched(title, artist, song):
            self.matchedContent(title: title, artist: artist, song: song)
        case .noMatch:
            self.messageContent(symbol: "questionmark.circle", symbolColor: .secondary, message: "No Match Found")
        case let .error(message):
            self.messageContent(symbol: "exclamationmark.triangle", symbolColor: .orange, message: message)
        }
    }

    private func activeStatus(_ status: String, isListening: Bool, progress: Double) -> some View {
        VStack(spacing: 8) {
            RecognitionSonarView(
                isListening: isListening,
                isBusy: !isListening,
                progress: progress,
                inputLevel: self.service.inputLevel,
                levelHistory: self.service.levelHistory,
                sourceSymbol: self.service.activeSource.symbolName,
                size: 56,
                onTap: { self.service.stop() },
            )
            .frame(height: 76)
            HStack(spacing: 8) {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("Stop") {
                    self.service.stop()
                }
                .controlSize(.small)
            }
        }
    }

    private func messageContent(symbol: String, symbolColor: Color, message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(symbolColor)
            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .lineLimit(3)
            HStack(spacing: 8) {
                if self.service.isPermissionError {
                    Button("Open Privacy Settings") {
                        self.openPrivacySettings()
                    }
                }
                Button("Try Again") {
                    self.startListening()
                }
                .compatGlassProminentButton()
            }
            .controlSize(.small)
        }
    }

    private func matchedContent(title: String, artist: String, song: Song?) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                self.matchedArtwork(song: song)
                VStack(alignment: .leading, spacing: 2) {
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
            HStack(spacing: 8) {
                Button {
                    self.playSong(song: song, fallbackQuery: "\(title) \(artist)")
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .compatGlassProminentButton()
                .keyboardShortcut(.defaultAction)

                Button {
                    SongRecognitionHistory.shared.record(title: title, artist: artist, song: song)
                    self.savedCurrentMatch = true
                } label: {
                    Label(self.savedCurrentMatch ? "Saved" : "Save", systemImage: self.savedCurrentMatch ? "checkmark" : "plus")
                        .frame(maxWidth: .infinity)
                }
                .disabled(self.savedCurrentMatch)

                Menu {
                    if let song {
                        Button("Play Next") {
                            self.services.player.queueEditor.insertNextInQueue([song])
                        }
                    }
                    Button("Identify Again") {
                        self.savedCurrentMatch = false
                        self.startListening()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
        }
    }

    private func matchedArtwork(song: Song?) -> some View {
        Group {
            if let song {
                SongThumbnailView(song: song, size: 56, cornerRadius: 8)
            } else {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 56, height: 56)
            }
        }
    }

    private func confirmationBanner(_ message: String) -> some View {
        Label(message, systemImage: self.playlistSaveIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            .font(.callout)
            .lineLimit(1)
            .symbolRenderingMode(.multicolor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .compatGlass(in: Self.tileShape)
            .transition(.opacity)
    }

    // MARK: - Collected songs

    private var filteredEntries: [SongRecognitionHistory.Entry] {
        let query = self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return self.history.entries }
        return self.history.entries.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.artist.localizedCaseInsensitiveContains(query)
        }
    }

    private var playableEntries: [SongRecognitionHistory.Entry] {
        self.history.entries.filter { $0.videoId != nil }
    }

    /// Collected video IDs, newest first, with duplicates removed.
    private var collectedVideoIds: [String] {
        var seen = Set<String>()
        var videoIds: [String] = []
        for entry in self.history.entries {
            guard let videoId = entry.videoId, seen.insert(videoId).inserted else { continue }
            videoIds.append(videoId)
        }
        return videoIds
    }


    private var collectedTile: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text("Collected")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(self.history.entries.count)")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                Spacer()
                if !self.playableEntries.isEmpty {
                    Button {
                        self.playAllCollected()
                    } label: {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.plain)
                    .help("Play All")
                    .accessibilityLabel("Play All")
                }
                Menu {
                    if self.services.auth.hasPersonalAccount, !self.collectedVideoIds.isEmpty {
                        Button("Save as Playlist") {
                            self.saveCollectedToPlaylist()
                        }
                        .disabled(self.isSavingPlaylist)
                        Divider()
                    }
                    Button("Clear All", role: .destructive) {
                        self.history.clearAll()
                    }
                } label: {
                    if self.isSavingPlaylist {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "ellipsis")
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
            .font(.system(size: 12))
            .padding(.horizontal, 6)
            .padding(.top, 2)

            if self.history.entries.count >= 5 {
                TextField("Filter", text: self.$searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }

            ScrollView {
                if self.filteredEntries.isEmpty {
                    Text("No Matches")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(self.filteredEntries) { entry in
                            self.entryRow(entry)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: self.historyListHeight)
        }
        .padding(6)
        .compatGlass(in: Self.tileShape)
    }

    /// Grows with the list up to a cap so the panel fits its content.
    private var historyListHeight: CGFloat {
        let rows = max(self.filteredEntries.count, 1)
        return min(CGFloat(rows) * 46, 230)
    }

    private func entryRow(_ entry: SongRecognitionHistory.Entry) -> some View {
        let isHovered = self.hoveredEntryID == entry.id
        return Button {
            self.playEntry(entry)
        } label: {
            HStack(spacing: 10) {
                self.entryArtwork(entry, isHovered: isHovered)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title)
                        .font(.callout)
                        .lineLimit(1)
                    Text(entry.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(entry.recognizedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                Color.primary.opacity(isHovered ? 0.08 : 0),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            self.hoveredEntryID = hovering ? entry.id : nil
        }
        .contextMenu {
            Button("Play Now") {
                self.playEntry(entry)
            }
            Button("Play Next") {
                self.playNext(entry)
            }
            Divider()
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

    private func entryArtwork(_ entry: SongRecognitionHistory.Entry, isHovered: Bool) -> some View {
        ZStack {
            if let url = entry.thumbnailURL {
                CachedAsyncImage(url: url, targetSize: CGSize(width: 36, height: 36)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    self.thumbnailPlaceholder
                }
            } else {
                self.thumbnailPlaceholder
            }
            if isHovered {
                Color.black.opacity(0.35)
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var thumbnailPlaceholder: some View {
        Rectangle()
            .fill(.quaternary)
            .overlay {
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
            }
    }

    // MARK: - Actions

    private func startListening() {
        self.service.startListening(client: self.services.client)
    }

    private func openPrivacySettings() {
        let urlString = self.service.activeSource == .systemAudio
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func song(for entry: SongRecognitionHistory.Entry) -> Song? {
        guard let videoId = entry.videoId else { return nil }
        return Song(
            id: videoId,
            title: entry.title,
            artists: entry.artist.isEmpty ? [] : [Artist.inline(name: entry.artist)],
            thumbnailURL: entry.thumbnailURL,
            videoId: videoId,
        )
    }

    private func saveCollectedToPlaylist() {
        let videoIds = self.collectedVideoIds
        guard !videoIds.isEmpty, !self.isSavingPlaylist else { return }
        self.isSavingPlaylist = true
        let client = self.services.client
        let formattedDate = Date.now.formatted(date: .abbreviated, time: .omitted)
        Task {
            do {
                _ = try await client.createPlaylist(
                    title: "Sangeet Collected (\(formattedDate))",
                    description: "Songs identified with Sangeet",
                    privacyStatus: .private,
                    videoIds: videoIds
                )
                self.showPlaylistConfirmation("Saved \(videoIds.count) songs to playlist", isError: false)
            } catch {
                self.showPlaylistConfirmation("Couldn't save playlist: \(error.localizedDescription)", isError: true)
            }
            self.isSavingPlaylist = false
        }
    }

    private func showPlaylistConfirmation(_ message: String, isError: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            self.playlistSaveConfirmation = message
            self.playlistSaveIsError = isError
        }
        self.playlistConfirmationTask?.cancel()
        self.playlistConfirmationTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                self.playlistSaveConfirmation = nil
            }
        }
    }

    private func playAllCollected() {
        let songs = self.playableEntries.compactMap { self.song(for: $0) }
        guard !songs.isEmpty else { return }
        let player = self.services.player
        Task {
            await player.playQueue(songs, startingAt: 0)
        }
    }

    private func playNext(_ entry: SongRecognitionHistory.Entry) {
        if let song = self.song(for: entry) {
            self.services.player.queueEditor.insertNextInQueue([song])
            return
        }
        let query = "\(entry.title) \(entry.artist)"
        let services = self.services
        Task {
            guard let response = try? await services.client.search(query, filter: .songs),
                  let found = response.songs.first
            else { return }
            services.player.queueEditor.insertNextInQueue([found])
        }
    }

    private func playEntry(_ entry: SongRecognitionHistory.Entry) {
        if let song = self.song(for: entry) {
            let player = self.services.player
            Task {
                await player.playWithRadio(song: song, intent: player.beginMusicPlaybackIntent())
            }
        } else {
            let query = "\(entry.title) \(entry.artist)"
            let services = self.services
            Task {
                guard let response = try? await services.client.search(query, filter: .songs),
                      let found = response.songs.first
                else { return }
                services.play(.song(videoId: found.videoId))
            }
        }
    }

    private func playSong(song: Song?, fallbackQuery: String) {
        if let song {
            let player = self.services.player
            Task {
                await player.playWithRadio(song: song, intent: player.beginMusicPlaybackIntent())
            }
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

    private func loadPlaylistsIfNeeded() {
        guard !self.loadedPlaylistsForMenu, self.services.auth.hasPersonalAccount else { return }
        self.loadedPlaylistsForMenu = true
        let client = self.services.client
        Task {
            if let content = try? await client.getLibraryContent() {
                self.userPlaylists = content.playlists
            }
        }
    }

    private func addTrack(_ track: Song, to playlist: Playlist) {
        let client = self.services.client
        Task {
            do {
                try await client.addSongToPlaylist(videoId: track.videoId, playlistId: playlist.id)
                self.showPlaylistConfirmation("Added to \(playlist.title)", isError: false)
            } catch {
                self.showPlaylistConfirmation("Couldn't add to playlist", isError: true)
            }
        }
    }
}
