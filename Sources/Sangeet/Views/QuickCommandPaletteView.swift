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
    case selectAudioOutput(String?)
    case searchMusic(String)
    case searchYouTube(String)
    case playSong(Song)
    case playYouTubeVideo(YouTubeVideo)
    case runAICommand(String)
    case navigateYouTube(YouTubeNavigationItem)
    case togglePopOutVideo
}

private struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let icon: String
    let section: String
    let keywords: String
    let action: PaletteAction
    /// Inline Music search result backing this row, when any. Drives the
    /// artwork thumbnail and the trailing add-to-queue button.
    var song: Song? = nil
    /// Inline YouTube search result backing this row, when any. Drives the
    /// 16:9 artwork thumbnail.
    var video: YouTubeVideo? = nil

    var keepsPresented: Bool {
        switch self.action {
        case .saveToPlaylistExpand, .addToPlaylist, .runAICommand:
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
    @State private var audioOutput = AudioOutputDeviceManager.shared
    @State private var query = ""
    @State private var selectedIndex = 0
    @State private var isShowingPlaylists = false
    @State private var loadedPlaylists: [Playlist]?
    @State private var isLoadingPlaylists = false
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var inlineSongs: [Song] = []
    @State private var inlineVideos: [YouTubeVideo] = []
    @State private var isSearchingInline = false
    @State private var isRunningAICommand = false
    @State private var aiCommandTask: Task<Void, Never>?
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
                if self.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   self.settings.appExperience.includesMusic
                {
                    self.aiChipsRow
                    Divider().opacity(0.4)
                }
                if let feedbackMessage {
                    self.feedbackRow(feedbackMessage)
                    Divider().opacity(0.4)
                }
                self.commandList
            }
            .frame(width: 580)
            .frame(maxHeight: 480)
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
        .task(id: self.query) {
            await self.searchInline()
        }
        .onDisappear {
            self.aiCommandTask?.cancel()
        }
        .onChange(of: self.isSearchFocused) { _, focused in
            // Keep typing and arrow keys inside the palette; clicks on rows or
            // the panel background must not hand focus to the window behind it.
            if !focused {
                Task { @MainActor in self.isSearchFocused = true }
            }
        }
        .onChange(of: self.query) { _, newQuery in
            self.anchorPointerForKeyboard()
            self.selectedIndex = 0
            self.keyboardScrollRequest &+= 1
            if newQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
                self.inlineSongs = []
                self.inlineVideos = []
                self.isSearchingInline = false
            }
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

            if self.isRunningAICommand || self.isSearchingInline {
                ProgressView()
                    .controlSize(.small)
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
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: self.feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(self.feedbackIsError ? .orange : .green)
            Text(message)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    // MARK: - AI chips

    private var aiChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(self.aiSuggestions, id: \.self) { suggestion in
                    Button {
                        self.runNaturalLanguageCommand(suggestion)
                    } label: {
                        Text(suggestion)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.quaternary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(self.isRunningAICommand)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    /// Contextual suggestions mirroring `CommandBarView`'s suggestions.
    private var aiSuggestions: [String] {
        if let track = self.player.currentTrack {
            let artist = track.artists.first?.name ?? ""
            return [
                self.player.isPlaying ? "Pause" : "Resume",
                artist.isEmpty ? "Play more like this" : "Play more by \(artist)",
                "I like this",
                "Add jazz to queue",
                "Skip this song",
                "What's in my queue?",
            ]
        }
        if !self.player.queue.isEmpty {
            return [
                "Play", "Shuffle my queue", "Clear queue",
                "Add more songs", "Play something different", "Start over",
            ]
        }
        return [
            "Play something chill", "Play top hits", "Shuffle my library",
            "Play upbeat music", "Workout playlist", "Something to focus",
        ]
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
                if let song = command.song {
                    SongThumbnailView(song: song, size: 30, cornerRadius: 5)
                } else if let video = command.video {
                    CachedAsyncImage(
                        url: video.thumbnailURL,
                        targetSize: CGSize(width: 88, height: 52)
                    ) { image in
                        image
                            .resizable()
                            .scaledToFill()
                    } placeholder: {
                        Rectangle()
                            .fill(.quaternary)
                            .overlay {
                                Image(systemName: "play.fill")
                                    .foregroundStyle(.secondary)
                            }
                    }
                    .frame(width: 44, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    Image(systemName: command.icon)
                        .font(.system(size: 13))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .frame(width: 20)
                }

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

                if isSelected, command.song == nil {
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
        .overlay(alignment: .trailing) {
            if let song = command.song {
                Button {
                    self.addInlineSongToQueue(song)
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add to queue")
                .padding(.trailing, 2)
            }
        }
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
        commands.append(self.navigationCommand(.listenTogether, title: "Listen Together"))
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

        // YouTube Navigation
        if self.settings.appExperience.includesVideo {
            commands.append(self.youTubeNavigationCommand(.home, title: "YouTube Home"))
            commands.append(self.youTubeNavigationCommand(.explore, title: "YouTube Explore"))
            commands.append(self.youTubeNavigationCommand(.shorts, title: "YouTube Shorts"))
            commands.append(self.youTubeNavigationCommand(.search, title: "YouTube Search"))
            if self.auth.hasPersonalAccount {
                commands.append(self.youTubeNavigationCommand(.subscriptions, title: "Subscriptions"))
                commands.append(self.youTubeNavigationCommand(.likedVideos, title: "Liked Videos"))
                commands.append(self.youTubeNavigationCommand(.watchLater, title: "Watch Later"))
                commands.append(self.youTubeNavigationCommand(.playlists, title: "YouTube Playlists"))
                commands.append(self.youTubeNavigationCommand(.history, title: "YouTube History"))
            }
        }

        // Playback — routed through `AppServices` so these control whichever
        // player (Music or YouTube) is currently active.
        let routesToVideo = self.model.services.routesToVideo
        let playbackSubtitle = routesToVideo
            ? self.model.services.youtubePlayer.currentVideo?.title
            : self.player.currentTrack?.title
        let isAnyPlaying = routesToVideo
            ? self.model.services.youtubePlayer.isPlaying
            : self.player.isPlaying
        commands.append(PaletteCommand(
            id: "play-pause",
            title: "Play/Pause",
            subtitle: playbackSubtitle,
            icon: isAnyPlaying ? "pause.fill" : "play.fill",
            section: "Playback",
            keywords: "play pause toggle resume youtube video",
            action: .playPause
        ))
        commands.append(PaletteCommand(
            id: "next-track",
            title: "Next Track",
            subtitle: playbackSubtitle,
            icon: "forward.fill",
            section: "Playback",
            keywords: "next skip forward track youtube video",
            action: .nextTrack
        ))
        commands.append(PaletteCommand(
            id: "previous-track",
            title: "Previous Track",
            subtitle: playbackSubtitle,
            icon: "backward.fill",
            section: "Playback",
            keywords: "previous back restart track youtube video",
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
        if self.isYouTubeMode || self.model.services.youtubePlayer.currentVideo != nil {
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
                keywords: "youtube picture in picture pip floating video",
                action: .togglePictureInPicture
            ))
            let isFloating = self.model.services.youtubePlayer.surfaceLocation == .floating
            commands.append(PaletteCommand(
                id: "youtube-pop-out",
                title: isFloating ? "Pop In Video Window" : "Pop Out Video Window",
                subtitle: self.model.services.youtubePlayer.currentVideo?.title,
                icon: isFloating ? "pip.exit" : "pip.enter",
                section: "YouTube Video",
                keywords: "youtube pop out pop in floating window video detach",
                action: .togglePopOutVideo
            ))
        }

        // Audio Output Devices
        let defaultName = self.audioOutput.systemDefaultDevice?.name
        commands.append(PaletteCommand(
            id: "audio-output.system-default",
            title: "Audio Output: System Default",
            subtitle: self.audioOutput.selectedDeviceUID == nil
                ? (defaultName.map { "Active · \($0)" } ?? "Active")
                : defaultName,
            icon: "speaker.wave.2",
            section: "Audio Output",
            keywords: "audio output device speaker headphones switch default",
            action: .selectAudioOutput(nil)
        ))
        for device in self.audioOutput.devices {
            let isSelected = self.audioOutput.selectedDeviceUID == device.uid
            commands.append(PaletteCommand(
                id: "audio-output.\(device.uid)",
                title: "Audio Output: \(device.name)",
                subtitle: isSelected ? "Active" : device.transportLabel,
                icon: device.symbolName,
                section: "Audio Output",
                keywords: "audio output device speaker headphones switch \(device.name) \(device.transportLabel ?? "")",
                action: .selectAudioOutput(device.uid)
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

    private func youTubeNavigationCommand(_ item: YouTubeNavigationItem, title: String) -> PaletteCommand {
        PaletteCommand(
            id: "yt-nav.\(item.rawValue)",
            title: title,
            subtitle: nil,
            icon: item.icon,
            section: "YouTube Navigation",
            keywords: "\(item.rawValue) \(item.displayName) youtube page go to navigate",
            action: .navigateYouTube(item)
        )
    }

    private func musicResultCommand(_ song: Song) -> PaletteCommand {
        let parts = [song.artistsDisplay, song.duration != nil ? song.durationDisplay : nil]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let subtitle: String? = parts.isEmpty ? nil : parts.joined(separator: " · ")
        return PaletteCommand(
            id: "inline-song-\(song.videoId)",
            title: song.title,
            subtitle: subtitle,
            icon: "music.note",
            section: "Music Results",
            keywords: "\(song.title) \(song.artistsDisplay) song music",
            action: .playSong(song),
            song: song
        )
    }

    private func youTubeResultCommand(_ video: YouTubeVideo) -> PaletteCommand {
        let parts = [video.channelName, video.lengthText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return PaletteCommand(
            id: "inline-video-\(video.videoId)",
            title: video.title,
            subtitle: parts.isEmpty ? nil : parts.joined(separator: " · "),
            icon: "play.rectangle.fill",
            section: "YouTube Results",
            keywords: "\(video.title) \(video.channelName ?? "") youtube video",
            action: .playYouTubeVideo(video),
            video: video
        )
    }

    private var filteredCommands: [PaletteCommand] {
        let trimmed = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let regular = self.allCommands.filter { command in
            trimmed.isEmpty
                || self.matches(trimmed, in: command)
                || (self.isShowingPlaylists && command.section == "Playlists")
        }

        guard !trimmed.isEmpty else {
            // Group by section in first-appearance order so the flat index used
            // for keyboard navigation matches the on-screen order.
            return self.sections(in: regular).flatMap { section in
                regular.filter { $0.section == section }
            }
        }

        var ordered: [PaletteCommand] = []

        // Live inline results first, active mode ahead of the other mode.
        if trimmed.count >= 2 {
            let musicResults = self.inlineSongs.map { self.musicResultCommand($0) }
            let youTubeResults = self.inlineVideos.map { self.youTubeResultCommand($0) }
            if self.isYouTubeMode {
                ordered += youTubeResults
                ordered += musicResults
            } else {
                ordered += musicResults
                ordered += youTubeResults
            }
        }

        // Matched commands, grouped by section in first-appearance order.
        ordered += self.sections(in: regular).flatMap { section in
            regular.filter { $0.section == section }
        }

        // Natural-language assistant row.
        if trimmed.count >= 2, self.settings.appExperience.includesMusic {
            let subtitle: String
            if #available(macOS 26.0, *), self.model.supportsCommandBar {
                subtitle = "Run natural-language music command with Apple Intelligence"
            } else {
                subtitle = "Run smart music command"
            }
            ordered.append(PaletteCommand(
                id: "assistant-ask",
                title: "Ask Sangeet: \"\(trimmed)\"",
                subtitle: subtitle,
                icon: "sparkles",
                section: "Assistant",
                keywords: "ask ai assistant \(trimmed)",
                action: .runAICommand(trimmed)
            ))
        }

        // Full-page search fallbacks last.
        ordered.append(PaletteCommand(
            id: "search-music-fallback",
            title: "Search Music for \"\(trimmed)\"",
            subtitle: nil,
            icon: "magnifyingglass",
            section: "Search",
            keywords: "search music youtube music find",
            action: .searchMusic(trimmed)
        ))
        ordered.append(PaletteCommand(
            id: "search-youtube-fallback",
            title: "Search YouTube for \"\(trimmed)\"",
            subtitle: nil,
            icon: "play.rectangle",
            section: "Search",
            keywords: "search youtube video find",
            action: .searchYouTube(trimmed)
        ))

        return ordered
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
            self.model.services.playPause()

        case .nextTrack:
            self.model.services.skip(forward: true)

        case .previousTrack:
            self.model.services.skip(forward: false)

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

        case let .selectAudioOutput(uid):
            AudioOutputDeviceManager.shared.selectDevice(uid: uid)

        case let .searchMusic(query):
            self.model.openMusicSearch(query: query)

        case let .searchYouTube(query):
            self.model.openYouTubeSearch(query: query)

        case let .playSong(song):
            self.settings.appSource = .music
            let player = self.player
            let intent = player.beginMusicPlaybackIntent()
            Task { await player.playWithRadio(song: song, intent: intent) }

        case let .playYouTubeVideo(video):
            self.settings.appSource = .video
            self.model.services.youtubePlayer.watchRequest = video

        case let .runAICommand(command):
            self.runNaturalLanguageCommand(command)

        case let .navigateYouTube(route):
            self.settings.appSource = .video
            self.model.videoRoute = route

        case .togglePopOutVideo:
            let youtubePlayer = self.model.services.youtubePlayer
            if youtubePlayer.surfaceLocation == .floating {
                youtubePlayer.requestPopIn()
            } else {
                youtubePlayer.popOutToWindow()
            }
        }
    }

    // MARK: - Inline search

    private func addInlineSongToQueue(_ song: Song) {
        if ListenTogetherService.shared.isActive {
            ListenTogetherService.shared.requestAdd(song)
        } else {
            self.player.appendToQueue([song])
        }
        self.feedbackIsError = false
        self.feedbackMessage = "Added to queue!"
    }

    private func searchInline() async {
        let trimmed = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            self.inlineSongs = []
            self.inlineVideos = []
            self.isSearchingInline = false
            return
        }

        try? await Task.sleep(for: .milliseconds(280))
        guard !Task.isCancelled else { return }

        self.isSearchingInline = true
        let includeMusic = self.settings.appExperience.includesMusic
        let includeVideo = self.settings.appExperience.includesVideo
        let client = self.model.services.client
        let youtubeClient = self.model.services.youtubeClient

        async let fetchedSongs: [Song] = {
            guard includeMusic else { return [] }
            let response = try? await client.search(trimmed, filter: .songs)
            return Array((response?.songs ?? []).prefix(5))
        }()
        async let fetchedVideos: [YouTubeVideo] = {
            guard includeVideo else { return [] }
            let response = try? await youtubeClient.search(query: trimmed, filter: .videos)
            return Array((response?.videos ?? []).prefix(4))
        }()
        let songs = await fetchedSongs
        let videos = await fetchedVideos

        guard !Task.isCancelled else { return }
        // `task(id:)` already cancels stale runs; this guards a query that
        // changed to an equivalent trimmed value without cancelling us.
        guard self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }

        self.inlineSongs = songs
        self.inlineVideos = videos
        self.isSearchingInline = false
    }

    // MARK: - Natural-language assistant

    private func runNaturalLanguageCommand(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !self.isRunningAICommand else { return }
        self.isRunningAICommand = true
        self.feedbackIsError = false
        self.feedbackMessage = nil

        let client = self.model.services.client
        let playerService = self.player
        self.aiCommandTask = Task { @MainActor in
            defer {
                self.isRunningAICommand = false
                self.aiCommandTask = nil
            }
            let executor = CommandExecutor(client: client, playerService: playerService)
            let reservation = playerService.reserveMusicPlaybackIntent()
            let intent: MusicIntent
            if let local = CommandIntentParser.localIntent(for: trimmed) {
                intent = local
            } else if #available(macOS 26.0, *) {
                do {
                    let parsed = try await FoundationModelsService.shared.resolveCommand(trimmed)
                    intent = parsed.intent(for: trimmed)
                } catch {
                    guard !Task.isCancelled else { return }
                    let aiError = AIError(error)
                    if aiError.isFallbackEligible {
                        intent = CommandIntentParser.fallbackIntent(for: trimmed)
                    } else if let message = aiError.userMessage {
                        self.feedbackIsError = true
                        self.feedbackMessage = message
                        return
                    } else {
                        intent = CommandIntentParser.fallbackIntent(for: trimmed)
                    }
                }
            } else {
                intent = CommandIntentParser.fallbackIntent(for: trimmed)
            }
            guard !Task.isCancelled else { return }

            if intent == .inspectQueue {
                await self.describeQueueForPalette(executor: executor)
                return
            }
            let outcome = await executor.execute(intent, reservation: reservation)
            await self.applyAIOutcome(outcome)
        }
    }

    private func describeQueueForPalette(executor: CommandExecutor) async {
        let playerService = self.player
        guard !playerService.queue.isEmpty else {
            await self.applyAIOutcome(.info(executor.queueSummary()))
            return
        }
        if #available(macOS 26.0, *) {
            do {
                let summary = try await FoundationModelsService.shared.describeQueue(
                    playerService.queue,
                    currentIndex: playerService.activePlaybackQueueIndex,
                    isPlaying: playerService.isPlaying
                ) { partial in
                    guard !Task.isCancelled else { return }
                    self.feedbackIsError = false
                    self.feedbackMessage = partial
                }
                await self.applyAIOutcome(.info(summary))
            } catch {
                guard !Task.isCancelled else { return }
                let lead = switch AIError(error) {
                case .cancelled: ""
                case .notAvailable: "Apple Intelligence wasn't available for a fuller queue analysis, so here's a quick summary:"
                case .timedOut, .sessionBusy: "Queue analysis took too long, so here's a quick summary:"
                default: "I couldn't finish the queue analysis cleanly, so here's a quick summary:"
                }
                if lead.isEmpty {
                    await self.applyAIOutcome(.info(executor.queueSummary()))
                } else {
                    await self.applyAIOutcome(.info("\(lead) \(executor.queueSummary())"))
                }
            }
        } else {
            await self.applyAIOutcome(.info(executor.queueSummary()))
        }
    }

    private func applyAIOutcome(_ outcome: CommandExecutor.Outcome) async {
        switch outcome {
        case let .done(text):
            self.feedbackIsError = false
            self.feedbackMessage = text
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self.onDismiss()
        case let .info(text):
            self.feedbackIsError = false
            self.feedbackMessage = text
        case let .failed(text):
            self.feedbackIsError = true
            self.feedbackMessage = text
        case let .openSearch(query):
            self.model.openMusicSearch(query: query)
            self.onDismiss()
        case .ignored:
            break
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
