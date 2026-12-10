import SwiftUI

@MainActor
struct AppServices {
    let auth = AuthService()
    let player = PlayerService()
    let client: any YTMusicClientProtocol
    let arbiter: PlaybackArbiter
    let accounts: AccountService
    let scrobbling: ScrobblingCoordinator
    let tracklist: NowPlayingTracklistProvider
    let syncedLyrics: SyncedLyricsService
    let notifications: NotificationService
    let updater = UpdaterService()
    let podcasts = PodcastsAvailabilityService()

    init() {
        let realClient = YTMusicClient(authService: self.auth, webKitManager: .shared)
        let mockClient = UITestConfig.isUITestMode ? MockUITestYTMusicClient() : nil
        self.client = mockClient ?? realClient
        self.accounts = AccountService(ytMusicClient: self.client, authService: self.auth, webKitManager: WebKitManager.shared)
        self.arbiter = PlaybackArbiter(playerService: self.player)
        self.syncedLyrics = SyncedLyricsService(providers: [YTMusicSyncedProvider(client: self.client), LRCLibProvider()])
        self.notifications = NotificationService(playerService: self.player)
        let mixParser = MixTracklistParser()
        self.tracklist = NowPlayingTracklistProvider(parser: mixParser)
        self.scrobbling = ScrobblingCoordinator(
            playerService: self.player,
            services: [LastFMService(credentialStore: KeychainCredentialStore())],
            mixTracklistParser: mixParser
        )
        let accounts = self.accounts
        realClient.brandIdProvider = { [weak accounts] in accounts?.currentBrandId }
        realClient.accountScopeProvider = { [weak accounts] in accounts?.currentAccountScopeID }
        mockClient?.activeAccountIdProvider = { [weak accounts] in accounts?.currentAccount?.id }
        self.wire()
    }

    private func wire() {
        self.player.setYTMusicClient(self.client)
        self.player.setAuthService(self.auth)
        self.player.setNowPlayingTracklistProvider(self.tracklist)
        PlayerService.shared = self.player
        SongLikeStatusManager.shared.setClient(self.client)
        AppIntentsBridge.shared.configureForLaunch(playerService: self.player, client: self.client, authService: self.auth)
        let accounts = self.accounts
        let auth = self.auth
        NativeMusicPlayer.shared.authBrandIdProvider = { [weak accounts] in accounts?.currentBrandId }
        NativeMusicPlayer.shared.isAuthenticatedProvider = { [weak auth] in auth?.hasPersonalAccount ?? false }
        for target in [self.auth.setAccountBoundaryHandlers, self.accounts.setAccountBoundaryHandlers] {
            target(
                { LibraryMutationActions.beginAccountBoundary() },
                { LibraryMutationActions.endAccountBoundary() },
                { await LibraryMutationActions.awaitAccountBoundaryDrain() }
            )
        }
        self.scrobbling.restoreAuthState()
        self.scrobbling.startMonitoring()
        let trackCacheLimitMB = SettingsManager.shared.trackCacheLimitMB
        Task {
            await LocalTrackCache.shared.setMaxDiskBytes(Int64(trackCacheLimitMB) * 1024 * 1024)
        }
    }

    var routesToVideo: Bool {
        false
    }

    var isPlaying: Bool {
        self.player.isPlaying
    }

    var canPlayPause: Bool {
        self.player.currentTrack != nil || self.player.pendingPlayVideoId != nil
    }

    var canSkip: Bool {
        self.player.currentEpisode == nil
    }

    func playPause() {
        Task { await self.player.playPause() }
    }

    func skip(forward: Bool) {
        if forward {
            Task { await self.player.next() }
        } else {
            Task { await self.player.previous() }
        }
    }

    func changeVolume(by delta: Double) {
        let volume = min(1, max(0, self.player.volume + delta))
        Task { await self.player.setVolume(volume) }
    }

    func play(_ content: URLHandler.ParsedContent) {
        switch content {
        case let .song(videoId), let .youtubeVideo(videoId):
            SettingsManager.shared.appSource = .music
            let intent = self.player.beginMusicPlaybackIntent()
            Task { await self.player.playWithRadio(song: Song.placeholder(videoId: videoId), intent: intent) }
        case .playlist, .album, .artist:
            DiagnosticsLogger.app.info("URL scheme only supports song playback")
        }
    }
}

extension View {
    func inject(_ services: AppServices) -> some View {
        self
            .environment(services.auth)
            .environment(WebKitManager.shared)
            .environment(services.player)
            .environment(services.accounts)
            .environment(services.scrobbling)
            .environment(services.tracklist)
            .environment(services.syncedLyrics)
            .environment(services.updater)
            .environment(services.podcasts)
            .environment(FavoritesManager.shared)
            .environment(SidebarPinnedItemsManager.shared)
            .environment(SongLikeStatusManager.shared)
            .environment(EqualizerService.shared)
            .environment(TrackDownloadManager.shared)
    }
}
