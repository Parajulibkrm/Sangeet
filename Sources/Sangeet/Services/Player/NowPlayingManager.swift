import AppKit
import Foundation
import MediaPlayer
import Observation

@MainActor
final class NowPlayingManager {
    enum NativeClaimPlaybackState: Equatable {
        case playing
        case paused

        var mediaPlayerPlaybackState: MPNowPlayingPlaybackState {
            self == .playing ? .playing : .paused
        }
    }

    enum NowPlayingClaim: Equatable {
        case handsOff
        case stateOnly(NativeClaimPlaybackState)
        case release
        case claim(title: String, artist: String, playbackState: NativeClaimPlaybackState)
    }

    enum NativeNowPlayingOwnership: Equatable {
        case none
        case stateOnly
        case claim
    }

    struct ActiveVideoClaim: Equatable {
        let title: String
        let artist: String
        let playbackState: NativeClaimPlaybackState
    }

    static let shared = NowPlayingManager()
    static let defaultSkipInterval: TimeInterval = 15

    private var playerService: PlayerService?
    private weak var youtubePlayerService: YouTubePlayerService?
    private weak var playbackArbiter: PlaybackArbiter?
    private var ownership: NativeNowPlayingOwnership = .none
    private var playbackObservation = UUID()
    private var lastArtworkURL: URL?
    private var cachedArtwork: NSImage?
    private var artworkTask: Task<Void, Never>?
    private var lastPublishedTrackId: String?
    private var lastPublishedIsPlaying: Bool?
    private var lastPublishedDuration: TimeInterval = 0
    private var lastPublishedProgress: TimeInterval = 0
    private var lastPublishedAt: Date?
    private var lastPublishedHadArtwork = false
    private var lastVideoArtworkURL: URL?
    private var cachedVideoArtwork: NSImage?
    private var videoArtworkTask: Task<Void, Never>?
    private var lastPublishedVideoId: String?
    private var lastPublishedVideoIsPlaying: Bool?
    private var lastPublishedVideoDuration: TimeInterval = 0
    private var lastPublishedVideoProgress: TimeInterval = 0
    private var lastPublishedVideoAt: Date?
    private var lastPublishedVideoHadArtwork = false
    private let settings = SettingsManager.shared
    private let commands: AsyncStream<(RemoteMusicCommandPayload, Double)>
    private let ingress: AsyncStream<(RemoteMusicCommandPayload, Double)>.Continuation

    private init() {
        (self.commands, self.ingress) = AsyncStream.makeStream()
    }

    static func desiredClaim(state: MusicPlaybackState, hasTrack: Bool, activeVideo: ActiveVideoClaim? = nil) -> NowPlayingClaim {
        if let activeVideo {
            return .claim(title: activeVideo.title, artist: activeVideo.artist, playbackState: activeVideo.playbackState)
        }
        switch state {
        case .playing: return .stateOnly(.playing)
        case .buffering, .loading: return .handsOff
        case .idle, .paused, .ended, .error: return hasTrack ? .stateOnly(.paused) : .release
        }
    }

    static func apply(
        _ claim: NowPlayingClaim,
        to center: any NowPlayingInfoPublishing,
        ownership: NativeNowPlayingOwnership
    ) -> NativeNowPlayingOwnership {
        switch (claim, ownership) {
        case (.handsOff, .none), (.release, .none):
            return .none
        case (.handsOff, .stateOnly):
            center.playbackState = .playing
            return .stateOnly
        case (.handsOff, .claim):
            guard center.hasNativeClaim else { return .none }
            center.playbackState = .playing
            return .claim
        case let (.stateOnly(state), _):
            if center.hasNativeClaim {
                center.clearNowPlayingInfo()
            }
            center.playbackState = state.mediaPlayerPlaybackState
            return .stateOnly
        case (.release, .stateOnly):
            center.playbackState = .stopped
            return .none
        case (.release, .claim):
            guard center.hasNativeClaim else { return .none }
            center.playbackState = .stopped
            center.clearNowPlayingInfo()
            return .none
        case let (.claim(title, artist, state), _):
            center.publishNativeClaim(title: title, artist: artist)
            center.playbackState = state.mediaPlayerPlaybackState
            return .claim
        }
    }

    static func hasTransportTarget(player: PlayerService, routesToYouTubeVideo: Bool = false) -> Bool {
        routesToYouTubeVideo || !player.hasNoLoadedMusicPlayback || !player.queueEntries.isEmpty
    }

    func configure(playerService: PlayerService) {
        guard self.playerService == nil else { return }
        self.playerService = playerService
        self.setupRemoteCommands()
        self.observeSettings()
        self.observePlayback()
        Task { [commands] in
            for await (payload, issuedAt) in commands {
                Task { await self.handle(payload, issuedAt: issuedAt) }
            }
        }
    }

    func configureYouTubeRouting(youtubePlayerService: YouTubePlayerService, arbiter: PlaybackArbiter) {
        self.youtubePlayerService = youtubePlayerService
        self.playbackArbiter = arbiter
        self.observePlayback()
    }

    func receive(_ payload: RemoteMusicCommandPayload) {
        self.ingress.yield((payload, Date().timeIntervalSince1970 * 1000))
    }

    @discardableResult
    func handleAppIntentCommand(_ payload: RemoteMusicCommandPayload) -> Bool {
        guard let player = self.playerService, Self.hasTransportTarget(player: player, routesToYouTubeVideo: self.routesToVideo) else { return false }
        self.receive(payload)
        return true
    }

    private var routesToVideo: Bool {
        self.playbackArbiter?.routesMediaKeysToVideo == true
    }

    private var activeVideoClaim: ActiveVideoClaim? {
        guard self.routesToVideo, let youtube = self.youtubePlayerService, let video = youtube.currentVideo else { return nil }
        let state: NativeClaimPlaybackState = youtube.isPlaying || youtube.isPlaybackLoading ? .playing : .paused
        return ActiveVideoClaim(title: video.title, artist: video.channelName ?? "", playbackState: state)
    }

    private var usesSkipStyle: Bool {
        self.settings.mediaControlStyle == .skipForwardBackward
    }

    /// Releases the cached artwork (and cancels its in-flight load) for
    /// whichever route is not currently active, so switching between music
    /// and video does not keep the unused route's image alive.
    func trimUnusedArtwork() {
        if self.routesToVideo {
            self.cachedArtwork = nil
            self.lastArtworkURL = nil
            self.artworkTask?.cancel()
            self.artworkTask = nil
        } else {
            self.cachedVideoArtwork = nil
            self.lastVideoArtworkURL = nil
            self.videoArtworkTask?.cancel()
            self.videoArtworkTask = nil
        }
    }

    private func updateNowPlaying() {
        self.trimUnusedArtwork()
        if self.routesToVideo {
            self.updateNowPlayingVideo()
            return
        }
        guard let player = self.playerService else { return }
        let center = MPNowPlayingInfoCenter.default()

        guard let track = player.currentTrack else {
            if self.ownership != .none {
                center.playbackState = .stopped
                center.clearNowPlayingInfo()
                self.ownership = .none
            }
            self.lastArtworkURL = nil
            self.cachedArtwork = nil
            self.artworkTask?.cancel()
            return
        }

        if track.thumbnailURL != self.lastArtworkURL {
            self.lastArtworkURL = track.thumbnailURL
            self.cachedArtwork = nil
            self.artworkTask?.cancel()
            if let url = track.thumbnailURL {
                self.artworkTask = Task { [weak self] in
                    guard let image = await ImageCache.shared.image(for: url, targetSize: CGSize(width: 256, height: 256)) else { return }
                    guard !Task.isCancelled, let self, self.lastArtworkURL == url else { return }
                    self.cachedArtwork = image
                    self.updateNowPlaying()
                }
            }
        }

        let isPlaying = player.state == .playing
        let duration = player.duration > 0 ? player.duration : (track.duration ?? 0)
        let progress = player.progress
        let hasArtwork = self.cachedArtwork != nil
        let now = Date()

        let trackChanged = self.lastPublishedTrackId != track.videoId
        let stateChanged = self.lastPublishedIsPlaying != isPlaying
        let durationChanged = abs(self.lastPublishedDuration - duration) > 0.5
        let artworkChanged = self.lastPublishedHadArtwork != hasArtwork
        let expectedProgress: TimeInterval = if let lastAt = self.lastPublishedAt, self.lastPublishedIsPlaying == true {
            self.lastPublishedProgress + now.timeIntervalSince(lastAt)
        } else {
            self.lastPublishedProgress
        }
        let seeked = abs(progress - expectedProgress) > 1.5

        guard trackChanged || stateChanged || durationChanged || artworkChanged || seeked else { return }

        let metadata = NativeNowPlayingMetadata(
            title: track.title,
            artist: track.artistsDisplay,
            album: track.album?.title,
            duration: duration,
            elapsedTime: progress,
            isPlaying: isPlaying,
            artwork: self.cachedArtwork
        )
        center.publishFullMetadata(metadata)
        self.ownership = .claim
        self.lastPublishedVideoId = nil
        self.lastPublishedTrackId = track.videoId
        self.lastPublishedIsPlaying = isPlaying
        self.lastPublishedDuration = duration
        self.lastPublishedProgress = progress
        self.lastPublishedAt = now
        self.lastPublishedHadArtwork = hasArtwork
    }

    private func updateNowPlayingVideo() {
        guard let youtube = self.youtubePlayerService else { return }
        let center = MPNowPlayingInfoCenter.default()

        guard let video = youtube.currentVideo else {
            if self.ownership != .none {
                center.playbackState = .stopped
                center.clearNowPlayingInfo()
                self.ownership = .none
            }
            self.lastVideoArtworkURL = nil
            self.cachedVideoArtwork = nil
            self.videoArtworkTask?.cancel()
            return
        }

        if video.thumbnailURL != self.lastVideoArtworkURL {
            self.lastVideoArtworkURL = video.thumbnailURL
            self.cachedVideoArtwork = nil
            self.videoArtworkTask?.cancel()
            if let url = video.thumbnailURL {
                self.videoArtworkTask = Task { [weak self] in
                    guard let image = await ImageCache.shared.image(for: url, targetSize: CGSize(width: 256, height: 256)) else { return }
                    guard !Task.isCancelled, let self, self.lastVideoArtworkURL == url else { return }
                    self.cachedVideoArtwork = image
                    self.updateNowPlaying()
                }
            }
        }

        let isPlaying = youtube.isPlaying || youtube.isPlaybackLoading
        let duration = youtube.duration
        let progress = youtube.progress
        let hasArtwork = self.cachedVideoArtwork != nil
        let now = Date()

        let videoChanged = self.lastPublishedVideoId != video.videoId
        let stateChanged = self.lastPublishedVideoIsPlaying != isPlaying
        let durationChanged = abs(self.lastPublishedVideoDuration - duration) > 0.5
        let artworkChanged = self.lastPublishedVideoHadArtwork != hasArtwork
        let expectedProgress: TimeInterval = if let lastAt = self.lastPublishedVideoAt, self.lastPublishedVideoIsPlaying == true {
            self.lastPublishedVideoProgress + now.timeIntervalSince(lastAt)
        } else {
            self.lastPublishedVideoProgress
        }
        let seeked = abs(progress - expectedProgress) > 1.5

        guard videoChanged || stateChanged || durationChanged || artworkChanged || seeked else { return }

        let metadata = NativeNowPlayingMetadata(
            title: video.title,
            artist: video.channelName ?? "",
            album: nil,
            duration: duration,
            elapsedTime: progress,
            isPlaying: isPlaying,
            artwork: self.cachedVideoArtwork
        )
        center.publishFullMetadata(metadata)
        self.ownership = .claim
        self.lastPublishedTrackId = nil
        self.lastPublishedVideoId = video.videoId
        self.lastPublishedVideoIsPlaying = isPlaying
        self.lastPublishedVideoDuration = duration
        self.lastPublishedVideoProgress = progress
        self.lastPublishedVideoAt = now
        self.lastPublishedVideoHadArtwork = hasArtwork
    }

    private func observePlayback() {
        let observation = UUID()
        self.playbackObservation = observation
        withObservationTracking {
            _ = self.playerService?.state
            _ = self.playerService?.currentTrack
            _ = self.playerService?.duration
            if self.playerService?.state == .playing {
                _ = self.playerService?.progress
            }
            _ = self.activeVideoClaim
            _ = self.youtubePlayerService?.currentVideo
            _ = self.youtubePlayerService?.isPlaying
            _ = self.youtubePlayerService?.isPlaybackLoading
            _ = self.youtubePlayerService?.duration
            if self.youtubePlayerService?.isPlaying == true {
                _ = self.youtubePlayerService?.progress
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.playbackObservation == observation else { return }
                self.observePlayback()
            }
        }
        self.updateNowPlaying()
    }

    private func observeSettings() {
        withObservationTracking {
            let useNextPrev = self.settings.mediaControlStyle == .nextPreviousTrack
            NativeMusicPlayer.shared.setPlaybackAudioQuality(self.settings.playbackAudioQuality)
            NativeMusicPlayer.shared.setLoudnessNormalizationEnabled(self.settings.loudnessNormalizationEnabled)
            NativeMusicPlayer.shared.setPlaybackRate(self.settings.musicPlaybackRate)
            NativeMusicPlayer.shared.setCrossfadeDuration(self.settings.crossfadeDuration)
            MPRemoteCommandCenter.shared().skipForwardCommand.isEnabled = !useNextPrev
            MPRemoteCommandCenter.shared().skipBackwardCommand.isEnabled = !useNextPrev
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeSettings() }
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let ingress = self.ingress
        let send: @Sendable (RemoteMusicCommandPayload) -> MPRemoteCommandHandlerStatus = { payload in
            ingress.yield((payload, Date().timeIntervalSince1970 * 1000))
            return .success
        }
        let fallbackInterval = Self.defaultSkipInterval
        let skipInterval: @Sendable (MPRemoteCommandEvent) -> TimeInterval = { ($0 as? MPSkipIntervalCommandEvent)?.interval ?? fallbackInterval }
        let targets: [(MPRemoteCommand, @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus)] = [
            (center.playCommand, { _ in send(.play) }),
            (center.pauseCommand, { _ in send(.pause) }),
            (center.togglePlayPauseCommand, { _ in send(.togglePlayPause) }),
            (center.nextTrackCommand, { _ in send(.nextPrevious(direction: .forward)) }),
            (center.previousTrackCommand, { _ in send(.nextPrevious(direction: .backward)) }),
            (center.skipForwardCommand, { send(.skip(interval: skipInterval($0), direction: .forward)) }),
            (center.skipBackwardCommand, { send(.skip(interval: skipInterval($0), direction: .backward)) }),
            (center.changePlaybackPositionCommand, { event in
                (event as? MPChangePlaybackPositionCommandEvent).map { send(.absoluteSeek(position: $0.positionTime)) } ?? .commandFailed
            }),
        ]
        for (command, handler) in targets {
            command.removeTarget(nil)
            command.isEnabled = true
            command.addTarget(handler: handler)
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.defaultSkipInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.defaultSkipInterval)]
        center.skipForwardCommand.isEnabled = self.usesSkipStyle
        center.skipBackwardCommand.isEnabled = self.usesSkipStyle
    }

    private func handle(_ payload: RemoteMusicCommandPayload, issuedAt: Double) async {
        if self.routesToVideo, let youtube = self.youtubePlayerService {
            await self.handleVideo(payload, issuedAt: issuedAt, youtube: youtube)
        } else if let player = self.playerService {
            await Self.handleMusic(payload, issuedAt: issuedAt, player: player, usesSkipStyle: self.usesSkipStyle)
        }
    }

    static func handleMusic(_ payload: RemoteMusicCommandPayload, issuedAt: Double, player: PlayerService, usesSkipStyle: Bool) async {
        guard issuedAt >= player.musicPlaybackIntentIssuedAt else { return }
        player.remoteCommandIssuedAt = issuedAt
        defer { player.remoteCommandIssuedAt = nil }
        player.beginMusicPlaybackIntent()
        switch payload {
        case .play: player.transport.resume()
        case .pause: player.transport.pause()
        case .togglePlayPause: await player.playPause()
        case let .nextPrevious(direction) where usesSkipStyle: await Self.skip(Self.defaultSkipInterval, direction, player: player)
        case let .skip(interval, direction) where usesSkipStyle: await Self.skip(interval, direction, player: player)
        case let .nextPrevious(direction), let .trackNavigation(direction), let .skip(_, direction):
            if direction == .forward {
                await player.next()
            } else {
                await player.previous()
            }
        case let .absoluteSeek(position) where position.isFinite && !player.isShowingAd: await player.seek(to: position)
        case .absoluteSeek: return
        }
    }

    private static func skip(_ interval: TimeInterval, _ direction: RemoteMusicCommandDirection, player: PlayerService) async {
        guard interval.isFinite, !player.isShowingAd, !player.hasNoLoadedMusicPlayback || !player.queueEntries.isEmpty else { return }
        await player.seek(to: max(0, player.progress + (direction == .forward ? interval : -interval)))
    }

    private func handleVideo(_ payload: RemoteMusicCommandPayload, issuedAt: Double, youtube: YouTubePlayerService) async {
        let seek = { (delta: TimeInterval) in youtube.handleRemoteSeek(to: max(0, youtube.progress + delta), issuedAtMilliseconds: issuedAt) }
        switch payload {
        case .play: youtube.handleRemoteResume(issuedAtMilliseconds: issuedAt)
        case .pause: youtube.handleRemotePause(issuedAtMilliseconds: issuedAt)
        case .togglePlayPause: youtube.handleRemoteTogglePlayPause(issuedAtMilliseconds: issuedAt)
        case let .nextPrevious(direction) where self.usesSkipStyle:
            seek(direction == .forward ? Self.defaultSkipInterval : -Self.defaultSkipInterval)
        case let .skip(interval, direction) where interval.isFinite: seek(direction == .forward ? interval : -interval)
        case .skip: return
        case .nextPrevious(.forward), .trackNavigation(.forward): await youtube.handleRemoteSkipForward(issuedAtMilliseconds: issuedAt)
        case .nextPrevious(.backward), .trackNavigation(.backward): youtube.handleRemoteSkipBackward(issuedAtMilliseconds: issuedAt)
        case let .absoluteSeek(position) where position.isFinite: youtube.handleRemoteSeek(to: position, issuedAtMilliseconds: issuedAt)
        case .absoluteSeek: return
        }
    }
}
