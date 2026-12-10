import AppKit
import SwiftUI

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

    var body: some View {
        VStack(spacing: 0) {
            self.topBar
            if let track = self.services.player.currentTrack {
                self.nowPlayingStrip(track: track)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            self.sourceSwitcher
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            self.heroSection
                .padding(.horizontal, 12)
            Divider()
                .padding(.top, 10)
            self.historySection
        }
        .frame(width: 340, height: self.services.player.currentTrack != nil ? 520 : 480)
    }

    // MARK: - Now playing mini-player

    private func nowPlayingStrip(track: Song) -> some View {
        let player = self.services.player
        let isLiked = player.currentTrackLikeStatus == .like
        return HStack(spacing: 10) {
            SongThumbnailView(song: track, size: 36, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(track.artistsDisplay)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                Button {
                    player.likeCurrentTrack()
                } label: {
                    Image(systemName: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                        .foregroundStyle(isLiked ? PackageResourceLookup.brandAccent : Color.secondary)
                }
                .help("Like")
                .accessibilityLabel("Like")
                if self.services.auth.hasPersonalAccount {
                    Menu {
                        if self.userPlaylists.isEmpty {
                            Text("Loading playlists…")
                        } else {
                            ForEach(self.userPlaylists) { playlist in
                                Button(playlist.title) {
                                    self.addTrack(track, to: playlist)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "text.badge.plus")
                            .foregroundStyle(Color.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add current track to playlist")
                    .onAppear { self.loadPlaylistsIfNeeded() }
                }
                Button {
                    Task { await player.playPause() }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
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
            .buttonStyle(.borderless)
            .font(.system(size: 12, weight: .medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.28), in: .rect(cornerRadius: 10))
    }

    // MARK: - Header

    private var topBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(PackageResourceLookup.brandAccent)
                .frame(width: 26, height: 26)
                .background(PackageResourceLookup.brandAccent.opacity(0.14), in: .rect(cornerRadius: 7))
            Text("Listen")
                .font(.headline)
            Spacer()
            Button {
                self.settings.recognitionAutoPlay.toggle()
            } label: {
                Image(systemName: self.settings.recognitionAutoPlay ? "play.circle.fill" : "play.circle")
                    .font(.system(size: 17))
                    .foregroundStyle(self.settings.recognitionAutoPlay ? PackageResourceLookup.brandAccent : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help("Auto-play identified song")
            .accessibilityLabel("Auto-play identified song")
            Button("Open") {
                self.showMainWindow()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var sourceSwitcher: some View {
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
    }

    // MARK: - Hero stage

    private var heroSection: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.primary.opacity(0.04))
                .overlay {
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                }
            self.heroContent
                .padding(14)
        }
        .frame(maxWidth: .infinity, minHeight: 168, maxHeight: 168)
    }

    @ViewBuilder
    private var heroContent: some View {
        switch self.service.state {
        case .idle:
            VStack(spacing: 8) {
                RecognitionSonarView(
                    isListening: false,
                    isBusy: false,
                    progress: 0,
                    inputLevel: 0,
                    levelHistory: [],
                    sourceSymbol: self.settings.recognitionAudioSource.symbolName,
                    size: 60,
                    onTap: { self.startListening() },
                )
                .frame(height: 80)
                Text("Tap to Identify Song")
                    .font(.subheadline.weight(.medium))
                Text(self.settings.recognitionAudioSource == .systemAudio
                    ? "Captures audio playing on your Mac"
                    : "Listens via your microphone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .requestingPermission:
            self.busyHero(status: "Requesting permission…")
        case let .listening(elapsed):
            VStack(spacing: 6) {
                RecognitionSonarView(
                    isListening: true,
                    isBusy: false,
                    progress: min(max(elapsed / 12.0, 0.0), 1.0),
                    inputLevel: self.service.inputLevel,
                    levelHistory: self.service.levelHistory,
                    sourceSymbol: self.service.activeSource.symbolName,
                    size: 60,
                    onTap: { self.service.stop() },
                )
                .frame(height: 80)
                Text("Listening via \(self.service.activeSource.longDisplayName)…")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Button("Stop") {
                    self.service.stop()
                }
                .controlSize(.small)
            }
        case .identifying:
            self.busyHero(status: "Identifying song…")
        case let .searchingYouTube(title, _):
            self.busyHero(status: "Finding \(title)…")
        case let .matched(title, artist, song):
            self.matchedCard(title: title, artist: artist, song: song)
        case .noMatch:
            VStack(spacing: 8) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
                Text("No match found")
                    .font(.subheadline.weight(.medium))
                Text(self.service.activeSource == .systemAudio
                    ? "Make sure audio is playing"
                    : "Make sure music is playing nearby")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Try Again") {
                    self.startListening()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(PackageResourceLookup.brandAccent)
            }
        case let .error(message):
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                HStack(spacing: 8) {
                    if self.service.isPermissionError {
                        Button("Open Privacy Settings") {
                            self.openPrivacySettings()
                        }
                        .controlSize(.small)
                    }
                    Button("Try Again") {
                        self.startListening()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(PackageResourceLookup.brandAccent)
                }
            }
        }
    }

    private func busyHero(status: String) -> some View {
        VStack(spacing: 8) {
            RecognitionSonarView(
                isListening: false,
                isBusy: true,
                progress: 0,
                inputLevel: self.service.inputLevel,
                levelHistory: self.service.levelHistory,
                sourceSymbol: self.service.activeSource.symbolName,
                size: 60,
                onTap: { self.service.stop() },
            )
            .frame(height: 80)
            Text(status)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Button("Stop") {
                self.service.stop()
            }
            .controlSize(.small)
        }
    }

    private func matchedCard(title: String, artist: String, song: Song?) -> some View {
        ZStack {
            if let url = song?.thumbnailURL {
                CachedAsyncImage(url: url, targetSize: CGSize(width: 320, height: 180)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Rectangle().fill(.quaternary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .blur(radius: 28)
                .opacity(0.35)
                .clipped()
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    self.matchedArtwork(song: song)
                    VStack(alignment: .leading, spacing: 3) {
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
                HStack(spacing: 6) {
                    Button {
                        self.playSong(song: song, fallbackQuery: "\(title) \(artist)")
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PackageResourceLookup.brandAccent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
                    Button {
                        SongRecognitionHistory.shared.record(title: title, artist: artist, song: song)
                        self.savedCurrentMatch = true
                    } label: {
                        Label(self.savedCurrentMatch ? "Saved" : "Save", systemImage: self.savedCurrentMatch ? "bookmark.fill" : "bookmark")
                    }
                    .controlSize(.small)
                    .disabled(self.savedCurrentMatch)
                    .help("Save to Collected Songs")
                    if let song {
                        Button {
                            self.services.player.queueEditor.insertNextInQueue([song])
                        } label: {
                            Image(systemName: "text.badge.plus")
                        }
                        .controlSize(.small)
                        .help("Play Next")
                    }
                    Spacer()
                    Button {
                        self.savedCurrentMatch = false
                        self.startListening()
                    } label: {
                        Image(systemName: "waveform")
                    }
                    .controlSize(.small)
                    .help("Identify Again")
                }
            }
        }
        .clipShape(.rect(cornerRadius: 12))
    }

    private func matchedArtwork(song: Song?) -> some View {
        Group {
            if let song {
                SongThumbnailView(song: song, size: 56, cornerRadius: 8)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [PackageResourceLookup.brandAccent, PackageResourceLookup.brandAccent.opacity(0.72)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing,
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 56, height: 56)
                .clipShape(.rect(cornerRadius: 8))
            }
        }
        .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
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

    private var historySection: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text("Collected")
                    .font(.subheadline.weight(.semibold))
                Text("\(self.history.entries.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                Spacer()
                if self.services.auth.hasPersonalAccount, !self.collectedVideoIds.isEmpty {
                    Button {
                        self.saveCollectedToPlaylist()
                    } label: {
                        if self.isSavingPlaylist {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "rectangle.stack.badge.plus")
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(PackageResourceLookup.brandAccent)
                    .disabled(self.isSavingPlaylist)
                    .help("Save collected songs to a YouTube Music playlist")
                    .accessibilityLabel("Save collected songs to a YouTube Music playlist")
                }
                if !self.playableEntries.isEmpty {
                    Button {
                        self.playAllCollected()
                    } label: {
                        Label("Play All", systemImage: "play.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundStyle(PackageResourceLookup.brandAccent)
                    .help("Play All")
                }
                if !self.history.entries.isEmpty {
                    Button("Clear", role: .destructive) {
                        self.history.clearAll()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)

            if let playlistSaveConfirmation {
                HStack(spacing: 6) {
                    Image(systemName: self.playlistSaveIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    Text(playlistSaveConfirmation)
                        .lineLimit(1)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(self.playlistSaveIsError ? Color.red : PackageResourceLookup.brandAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    (self.playlistSaveIsError ? Color.red : PackageResourceLookup.brandAccent).opacity(0.12),
                    in: .rect(cornerRadius: 8)
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .transition(.opacity)
            }

            if self.history.entries.count >= 5 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    TextField("Filter collected…", text: self.$searchQuery)
                        .textFieldStyle(.plain)
                        .font(.subheadline)
                    if !self.searchQuery.isEmpty {
                        Button {
                            self.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 8))
                .padding(.horizontal, 12)
            }

            ScrollView {
                if self.history.entries.isEmpty {
                    Text("Identified songs will be collected here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else if self.filteredEntries.isEmpty {
                    Text("No collected songs match “\(self.searchQuery)”.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 20)
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(self.filteredEntries) { entry in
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
        let isHovered = self.hoveredEntryID == entry.id
        return Button {
            self.playEntry(entry)
        } label: {
            HStack(spacing: 10) {
                self.entryArtwork(entry, isHovered: isHovered)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(entry.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(entry.recognizedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(isHovered ? 0.06 : 0.0), in: .rect(cornerRadius: 8))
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
                CachedAsyncImage(url: url, targetSize: CGSize(width: 38, height: 38)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    self.thumbnailPlaceholder
                }
                .frame(width: 38, height: 38)
                .clipShape(.rect(cornerRadius: 6))
            } else {
                self.thumbnailPlaceholder
                    .frame(width: 38, height: 38)
                    .clipShape(.rect(cornerRadius: 6))
            }
            if isHovered {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.35))
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 38, height: 38)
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
