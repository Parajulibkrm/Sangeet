import AppKit
import SwiftUI

private enum PaletteAction {
    case navigation(NavigationItem)
    case switchSource(AppSource)
    case playPause
    case nextTrack
    case previousTrack
    case toggleShuffle
    case cycleRepeat
    case likeCurrentTrack
    case toggleMiniPlayer
    case toggleFloatingLyrics
    case toggleEqualizer
    case identifyMicrophone
    case identifySystemAudio
    case voiceSearch
    case saveToPlaylistExpand
    case addToPlaylist(Playlist)
    case toggleAudioOnly
    case togglePictureInPicture
    case eqPreset(EQPreset)
    case searchMusic(String)
    case searchYouTube(String)
}

private struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let icon: String
    let section: String
    let keywords: String
    let action: PaletteAction

    var keepsPresented: Bool {
        switch self.action {
        case .saveToPlaylistExpand, .addToPlaylist:
            true
        default:
            false
        }
    }
}

/// Spotlight/Raycast-style in-app quick command palette (`⌘K`).
struct QuickCommandPaletteView: View {
    let model: MainWindowModel
    let onDismiss: () -> Void

    @State private var settings = SettingsManager.shared
    @State private var equalizer = EqualizerService.shared
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var isShowingPlaylists = false
    @State private var loadedPlaylists: [Playlist]?
    @State private var isLoadingPlaylists = false
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    /// Screen-space pointer location captured at the last keyboard interaction.
    /// While the pointer hasn't physically moved from here, hover events (which
    /// also fire when rows scroll or re-render under a resting cursor) must not
    /// steal the keyboard selection.
    @State private var keyboardPointerAnchor: CGPoint?
    /// Bumped only for keyboard-driven selection changes so hover never auto-scrolls the list.
    @State private var keyboardScrollRequest = 0
    @FocusState private var isSearchFocused: Bool

    private var player: PlayerService {
        self.model.services.player
    }

    private var auth: AuthService {
        self.model.services.auth
    }

    private var isYouTubeMode: Bool {
        self.settings.appSource == .video
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { self.onDismiss() }

            VStack(spacing: 0) {
                self.searchRow
                Divider().opacity(0.4)
                if let feedbackMessage {
                    self.feedbackRow(feedbackMessage)
                    Divider().opacity(0.4)
                }
                self.commandList
            }
            .frame(width: 540)
            .frame(maxHeight: 420)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
            .padding(24)
        }
        .onExitCommand { self.onDismiss() }
        .onAppear {
            self.anchorPointerForKeyboard()
            self.isSearchFocused = true
        }
        .task {
            // The first focus request can land before the field is in the responder chain.
            await Task.yield()
            self.isSearchFocused = true
        }
        .onChange(of: self.isSearchFocused) { _, focused in
            // Keep typing and arrow keys inside the palette; clicks on rows or
            // the panel background must not hand focus to the window behind it.
            if !focused {
                Task { @MainActor in self.isSearchFocused = true }
            }
        }
        .onChange(of: self.query) { _, _ in
            self.anchorPointerForKeyboard()
            self.selectedIndex = 0
            self.keyboardScrollRequest &+= 1
        }
    }

    // MARK: - Search field

    private var searchRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)

            TextField("Type a command, page, EQ preset, or song…", text: self.$query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused(self.$isSearchFocused)
                .onSubmit { self.executeSelected() }
                .onKeyPress(.downArrow) { self.moveSelection(by: 1) }
                .onKeyPress(.upArrow) { self.moveSelection(by: -1) }
                .onKeyPress(.tab) { self.moveSelection(by: 1) }
                .onKeyPress(keys: [.init("n"), .init("p")]) { press in
                    guard press.modifiers == .control else { return .ignored }
                    return self.moveSelection(by: press.key == .init("n") ? 1 : -1)
                }
                .onKeyPress(.escape) {
                    self.onDismiss()
                    return .handled
                }

            if !self.query.isEmpty {
                Button {
                    self.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func feedbackRow(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: self.feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(self.feedbackIsError ? .orange : .green)
            Text(message)
                .font(.system(size: 13))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    // MARK: - Command list

    private var commandList: some View {
        let commands = self.filteredCommands
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if commands.isEmpty {
                        Text("No matching commands")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(self.sections(in: commands), id: \.self) { section in
                            Text(section)
                                .id(self.sectionHeaderID(section))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 12)
                                .padding(.top, 10)
                                .padding(.bottom, 3)

                            ForEach(commands.filter { $0.section == section }) { command in
                                self.commandRow(command, in: commands)
                            }
                        }
                    }

                    if self.isShowingPlaylists, self.isLoadingPlaylists {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading playlists…")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    } else if self.isShowingPlaylists, self.loadedPlaylists?.isEmpty == true {
                        Text("No playlists found")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }
                }
                .padding(8)
            }
            .onChange(of: self.keyboardScrollRequest) { _, _ in
                let index = self.selectedIndex
                guard commands.indices.contains(index) else { return }
                // `nil` anchor scrolls the minimum needed to reveal the row.
                if index == 0 {
                    proxy.scrollTo(self.sectionHeaderID(commands[0].section), anchor: .top)
                } else {
                    proxy.scrollTo(commands[index].id, anchor: nil)
                }
            }
        }
    }

    private func commandRow(_ command: PaletteCommand, in commands: [PaletteCommand]) -> some View {
        let isSelected = commands.indices.contains(self.selectedIndex)
            && commands[self.selectedIndex].id == command.id
        return Button {
            self.execute(command)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: command.icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(command.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                    if let subtitle = command.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "arrow.turn.down.left")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(command.id)
        .onContinuousHover { phase in
            guard case .active = phase, self.pointerMovedSinceKeyboard(),
                  let index = commands.firstIndex(where: { $0.id == command.id }),
                  index != self.selectedIndex
            else { return }
            self.selectedIndex = index
        }
    }

    private func sectionHeaderID(_ section: String) -> String {
        "section.\(section)"
    }

    private func anchorPointerForKeyboard() {
        self.keyboardPointerAnchor = NSEvent.mouseLocation
    }

    /// True once the user has physically moved the pointer since the last keyboard interaction.
    private func pointerMovedSinceKeyboard() -> Bool {
        guard let anchor = self.keyboardPointerAnchor else { return true }
        let location = NSEvent.mouseLocation
        guard hypot(location.x - anchor.x, location.y - anchor.y) > 2 else { return false }
        self.keyboardPointerAnchor = nil
        return true
    }

    private func sections(in commands: [PaletteCommand]) -> [String] {
        var result: [String] = []
        for command in commands where !result.contains(command.section) {
            result.append(command.section)
        }
        return result
    }

    // MARK: - Commands

    private var allCommands: [PaletteCommand] {
        var commands: [PaletteCommand] = []

        // Navigation
        commands.append(self.navigationCommand(.home))
        commands.append(self.navigationCommand(.explore))
        commands.append(self.navigationCommand(.search, title: "Search Music"))
        commands.append(self.navigationCommand(.library))
        commands.append(self.navigationCommand(.likedMusic))
        commands.append(self.navigationCommand(.downloads, title: "Offline Downloads"))
        commands.append(self.navigationCommand(.history))
        commands.append(self.navigationCommand(.podcasts))
        commands.append(PaletteCommand(
            id: "switch-source",
            title: self.isYouTubeMode ? "Switch to Music" : "Switch to YouTube",
            subtitle: nil,
            icon: self.isYouTubeMode ? "music.note" : "play.rectangle.fill",
            section: "Navigation",
            keywords: "switch youtube music video source",
            action: .switchSource(self.isYouTubeMode ? .music : .video)
        ))

        // Playback
        commands.append(PaletteCommand(
            id: "play-pause",
            title: "Play/Pause",
            subtitle: self.player.currentTrack?.title,
            icon: self.player.isPlaying ? "pause.fill" : "play.fill",
            section: "Playback",
            keywords: "play pause toggle resume",
            action: .playPause
        ))
        commands.append(PaletteCommand(
            id: "next-track",
            title: "Next Track",
            subtitle: nil,
            icon: "forward.fill",
            section: "Playback",
            keywords: "next skip forward track",
            action: .nextTrack
        ))
        commands.append(PaletteCommand(
            id: "previous-track",
            title: "Previous Track",
            subtitle: nil,
            icon: "backward.fill",
            section: "Playback",
            keywords: "previous back restart track",
            action: .previousTrack
        ))
        commands.append(PaletteCommand(
            id: "toggle-shuffle",
            title: "Toggle Shuffle",
            subtitle: self.shuffleSubtitle,
            icon: "shuffle",
            section: "Playback",
            keywords: "shuffle random",
            action: .toggleShuffle
        ))
        commands.append(PaletteCommand(
            id: "cycle-repeat",
            title: "Cycle Repeat",
            subtitle: self.repeatSubtitle,
            icon: "repeat",
            section: "Playback",
            keywords: "repeat loop cycle all one",
            action: .cycleRepeat
        ))
        commands.append(PaletteCommand(
            id: "like-current-track",
            title: "Like Current Track",
            subtitle: self.player.currentTrack?.title,
            icon: "heart.fill",
            section: "Playback",
            keywords: "like love favorite heart rate",
            action: .likeCurrentTrack
        ))
        commands.append(PaletteCommand(
            id: "toggle-mini-player",
            title: "Toggle Mini Player",
            subtitle: self.player.isMiniPlayerVisible ? "Visible" : nil,
            icon: "rectangle.on.rectangle",
            section: "Playback",
            keywords: "mini player miniplayer overlay floating window",
            action: .toggleMiniPlayer
        ))
        commands.append(PaletteCommand(
            id: "toggle-floating-lyrics",
            title: "Toggle Floating Lyrics",
            subtitle: FloatingLyricsWindowController.shared.isVisible ? "Visible" : nil,
            icon: "quote.bubble",
            section: "Playback",
            keywords: "floating lyrics overlay pill",
            action: .toggleFloatingLyrics
        ))
        commands.append(PaletteCommand(
            id: "toggle-equalizer",
            title: "Toggle Equalizer",
            subtitle: self.equalizer.settings.isEnabled ? "On" : "Off",
            icon: "equalizer",
            section: "Playback",
            keywords: "eq equalizer audio toggle",
            action: .toggleEqualizer
        ))

        // Recognition & Search
        commands.append(PaletteCommand(
            id: "identify-microphone",
            title: "Identify Playing Song",
            subtitle: "Microphone",
            icon: "mic.fill",
            section: "Recognition & Search",
            keywords: "identify song microphone recognize shazam listen",
            action: .identifyMicrophone
        ))
        commands.append(PaletteCommand(
            id: "identify-system-audio",
            title: "Identify Mac Audio",
            subtitle: "System Audio",
            icon: "speaker.wave.2.fill",
            section: "Recognition & Search",
            keywords: "identify mac audio system audio recognize listen capture",
            action: .identifySystemAudio
        ))
        commands.append(PaletteCommand(
            id: "voice-search",
            title: "Voice Search",
            subtitle: nil,
            icon: "waveform",
            section: "Recognition & Search",
            keywords: "voice search speak microphone dictate",
            action: .voiceSearch
        ))

        // Playlist action
        if self.player.currentTrack != nil, self.auth.hasPersonalAccount {
            commands.append(PaletteCommand(
                id: "save-current-track-to-playlist",
                title: "Save Current Track to Playlist…",
                subtitle: self.player.currentTrack?.title,
                icon: "music.note.list",
                section: "Playlist Action",
                keywords: "save add current track playlist library",
                action: .saveToPlaylistExpand
            ))

            if self.isShowingPlaylists, let playlists = self.loadedPlaylists {
                for playlist in playlists {
                    commands.append(PaletteCommand(
                        id: "playlist.\(playlist.id)",
                        title: playlist.title,
                        subtitle: playlist.trackCountDisplay,
                        icon: "music.note.list",
                        section: "Playlists",
                        keywords: "playlist add save",
                        action: .addToPlaylist(playlist)
                    ))
                }
            }
        }

        // YouTube Video
        if self.isYouTubeMode {
            commands.append(PaletteCommand(
                id: "youtube-audio-only",
                title: "Toggle Audio-Only Mode",
                subtitle: YouTubeAudioOnlyState.shared.isEnabled ? "On" : "Off",
                icon: "waveform",
                section: "YouTube Video",
                keywords: "youtube audio only background music mode video off",
                action: .toggleAudioOnly
            ))
            commands.append(PaletteCommand(
                id: "youtube-picture-in-picture",
                title: "Toggle Picture-in-Picture",
                subtitle: nil,
                icon: "rectangle.on.rectangle.angled",
                section: "YouTube Video",
                keywords: "youtube picture in picture pip pop out floating video",
                action: .togglePictureInPicture
            ))
        }

        // EQ Presets (mirrors EqualizerSettingsView: Custom only when already active)
        for preset in EQPreset.allCases where preset != .custom || self.equalizer.settings.preset == .custom {
            commands.append(PaletteCommand(
                id: "eq.\(preset.rawValue)",
                title: preset.displayName,
                subtitle: "EQ Preset",
                icon: "equalizer",
                section: "EQ Presets",
                keywords: "eq equalizer preset \(preset.rawValue) \(preset.displayName)",
                action: .eqPreset(preset)
            ))
        }

        return commands
    }

    private var shuffleSubtitle: String {
        switch self.player.shuffleMode {
        case .off: "Off"
        case .on: "On"
        case .smart: "Smart"
        }
    }

    private var repeatSubtitle: String {
        switch self.player.repeatMode {
        case .off: "Off"
        case .all: "All"
        case .one: "One"
        }
    }

    private func navigationCommand(_ item: NavigationItem, title: String? = nil) -> PaletteCommand {
        PaletteCommand(
            id: "nav.\(item.rawValue)",
            title: title ?? item.displayName,
            subtitle: nil,
            icon: item.icon,
            section: "Navigation",
            keywords: "\(item.rawValue) \(item.displayName) page go to navigate",
            action: .navigation(item)
        )
    }

    private var filteredCommands: [PaletteCommand] {
        let trimmed = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        var commands = self.allCommands.filter { command in
            trimmed.isEmpty
                || self.matches(trimmed, in: command)
                || (self.isShowingPlaylists && command.section == "Playlists")
        }

        if !trimmed.isEmpty {
            commands.append(PaletteCommand(
                id: "search-music-fallback",
                title: "Search Music for \"\(trimmed)\"",
                subtitle: nil,
                icon: "magnifyingglass",
                section: "Search",
                keywords: "search music youtube music find",
                action: .searchMusic(trimmed)
            ))
            commands.append(PaletteCommand(
                id: "search-youtube-fallback",
                title: "Search YouTube for \"\(trimmed)\"",
                subtitle: nil,
                icon: "play.rectangle",
                section: "Search",
                keywords: "search youtube video find",
                action: .searchYouTube(trimmed)
            ))
        }

        // Group by section in first-appearance order so the flat index used for
        // keyboard navigation matches the on-screen order.
        return self.sections(in: commands).flatMap { section in
            commands.filter { $0.section == section }
        }
    }

    private func matches(_ query: String, in command: PaletteCommand) -> Bool {
        let haystack = [command.title, command.subtitle ?? "", command.section, command.keywords]
            .joined(separator: " ")
            .lowercased()
        let needle = query.lowercased()
        if haystack.contains(needle) {
            return true
        }
        // Fuzzy fallback: query characters appear in order.
        var index = haystack.startIndex
        for character in needle {
            guard let found = haystack[index...].firstIndex(of: character) else { return false }
            index = haystack.index(after: found)
        }
        return true
    }

    // MARK: - Execution

    private func moveSelection(by step: Int) -> KeyPress.Result {
        let commands = self.filteredCommands
        guard !commands.isEmpty else { return .ignored }
        self.anchorPointerForKeyboard()
        let current = commands.indices.contains(self.selectedIndex) ? self.selectedIndex : 0
        self.selectedIndex = (current + step + commands.count) % commands.count
        self.keyboardScrollRequest &+= 1
        return .handled
    }

    private func executeSelected() {
        let commands = self.filteredCommands
        guard commands.indices.contains(self.selectedIndex) else { return }
        self.execute(commands[self.selectedIndex])
    }

    private func execute(_ command: PaletteCommand) {
        let keepsPresented = command.keepsPresented
        self.perform(command.action)
        if keepsPresented {
            self.isSearchFocused = true
        } else {
            self.onDismiss()
        }
    }

    private func perform(_ action: PaletteAction) {
        switch action {
        case let .navigation(item):
            self.settings.appSource = .music
            self.model.select(.item(item))

        case let .switchSource(source):
            self.settings.appSource = source

        case .playPause:
            let player = self.player
            Task { await player.playPause() }

        case .nextTrack:
            let player = self.player
            Task { await player.next() }

        case .previousTrack:
            let player = self.player
            Task { await player.previous() }

        case .toggleShuffle:
            self.player.toggleShuffle()

        case .cycleRepeat:
            self.player.cycleRepeatMode()

        case .likeCurrentTrack:
            self.player.likeCurrentTrack()

        case .toggleMiniPlayer:
            _ = self.player.presentation.toggleMiniPlayer()

        case .toggleFloatingLyrics:
            FloatingLyricsWindowController.shared.toggle(playerService: self.player)

        case .toggleEqualizer:
            EqualizerService.shared.setEnabled(!EqualizerService.shared.settings.isEnabled)

        case .identifyMicrophone:
            self.settings.recognitionAudioSource = .microphone
            self.model.sheet = .songRecognition

        case .identifySystemAudio:
            self.settings.recognitionAudioSource = .systemAudio
            self.model.sheet = .songRecognition

        case .voiceSearch:
            self.model.sheet = .voiceSearch

        case .saveToPlaylistExpand:
            self.isShowingPlaylists = true
            self.loadPlaylistsIfNeeded()

        case let .addToPlaylist(playlist):
            self.addCurrentTrack(to: playlist)

        case .toggleAudioOnly:
            NativeYouTubePlayer.shared.setAudioOnlyMode(!NativeYouTubePlayer.shared.isAudioOnlyMode)

        case .togglePictureInPicture:
            YouTubePiPManager.shared.togglePictureInPicture()

        case let .eqPreset(preset):
            EqualizerService.shared.apply(preset: preset)
            EqualizerService.shared.setEnabled(true)

        case let .searchMusic(query):
            self.model.openMusicSearch(query: query)

        case let .searchYouTube(query):
            self.model.openYouTubeSearch(query: query)
        }
    }

    private func loadPlaylistsIfNeeded() {
        guard self.loadedPlaylists == nil, !self.isLoadingPlaylists else { return }
        self.isLoadingPlaylists = true
        let client = self.model.services.client
        Task { @MainActor in
            defer { self.isLoadingPlaylists = false }
            do {
                self.loadedPlaylists = try await client.getLibraryContent().playlists
            } catch {
                self.feedbackIsError = true
                self.feedbackMessage = "Could not load playlists."
            }
        }
    }

    private func addCurrentTrack(to playlist: Playlist) {
        guard let videoId = self.player.currentTrack?.videoId else { return }
        let client = self.model.services.client
        let onDismiss = self.onDismiss
        Task { @MainActor in
            do {
                try await client.addSongToPlaylist(videoId: videoId, playlistId: playlist.id)
                self.feedbackIsError = false
                self.feedbackMessage = "Added to \(playlist.title)!"
                try? await Task.sleep(for: .milliseconds(1100))
                guard !Task.isCancelled else { return }
                onDismiss()
            } catch {
                self.feedbackIsError = true
                self.feedbackMessage = "Could not add to \(playlist.title)."
            }
        }
    }
}
