import AppKit
import Darwin
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    weak var playerService: PlayerService?
    weak var scrobblingCoordinator: ScrobblingCoordinator?
    weak var syncedLyricsService: SyncedLyricsService?
    weak var mainWindowModel: MainWindowModel?
    var urlHandler: (@MainActor (URL) -> Void)? {
        didSet { self.deliverPendingURLs() }
    }

    private var pendingURLs: [URL] = []
    private weak var mainWindow: NSWindow?
    private var isTerminating = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    func applicationWillFinishLaunching(_: Notification) {
        URLCache.shared = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 20 * 1024 * 1024)
        SettingsManager.shared.appearance.apply()
    }

    func applicationDidFinishLaunching(_: Notification) {
        if !UITestConfig.isRunningUnitTests {
            UNUserNotificationCenter.current().delegate = self
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.trimMemoryForPressure() }
            }
            source.resume()
            self.memoryPressureSource = source
        }
        if UITestConfig.isUITestMode {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(self.systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(self.systemDidWake), name: NSWorkspace.didWakeNotification, object: nil
        )
        if SettingsManager.shared.appExperience.includesMusic {
            self.playerService?.session.restore()
        } else {
            self.playerService?.session.loadOwnerScopeWithoutRestoring()
        }
    }

    func applicationWillTerminate(_: Notification) {
        self.memoryPressureSource?.cancel()
        self.memoryPressureSource = nil
        self.playerService?.session.save()
    }

    func applicationShouldTerminate(_ application: NSApplication) -> NSApplication.TerminateReply {
        defer { self.isTerminating = true }
        guard let scrobblingCoordinator else { return .terminateNow }
        guard !self.isTerminating else { return .terminateLater }
        Task {
            await scrobblingCoordinator.prepareForTermination()
            self.playerService?.session.save()
            application.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        UITestConfig.isUITestMode
    }

    func applicationDidResignActive(_: Notification) {
        APICache.shared.pruneExpired()
    }

    func applicationDidBecomeActive(_: Notification) {
        let application = NSApplication.shared
        guard !self.revealMiniPlayer(),
              ![application.keyWindow, application.mainWindow].contains(where: { $0.map(Self.isAuxiliary) == true })
        else { return }
        self.revealMainWindow(activating: false)
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        guard !self.revealMiniPlayer() else { return false }
        self.revealMainWindow(activating: false)
        return true
    }

    func application(_: NSApplication, open urls: [URL]) {
        self.pendingURLs.append(contentsOf: urls)
        self.deliverPendingURLs()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !UITestConfig.isUITestMode, !self.isTerminating else { return true }
        self.mainWindowModel?.isMainWindowHidden = true
        sender.orderOut(nil)
        self.trimMemoryForPressure()
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? NSWindow === self.mainWindow {
            self.mainWindowModel?.isMainWindowHidden = false
        }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        if notification.object as? NSWindow === self.mainWindow {
            self.mainWindowModel?.isMainWindowHidden = false
        }
    }

    @MainActor private func trimMemoryForPressure() {
        ImageCache.shared.trimMemoryCache()
        ColorExtractor.clearCache()
        HomeItemCardArt.trimMemoryCache()
        Romanizer.clearCache()
        APICache.shared.trimForBackground()
        URLCache.shared.removeAllCachedResponses()
        NowPlayingManager.shared.trimUnusedArtwork()
        let currentVideoId = self.playerService?.currentTrack?.videoId
        self.syncedLyricsService?.trimCache(keeping: currentVideoId)
        FloatingLyricsWindowController.shared.syncedLyricsService.trimCache(keeping: currentVideoId)
        Task { await JSCChallengeSolver.shared.releaseContextNow() }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    func registerMainWindow(_ window: NSWindow) {
        guard !Self.isAuxiliary(window), self.mainWindow !== window else { return }
        window.delegate = self
        MainWindowLayout.configureKnownPrimaryWindow(window)
        self.mainWindow = window
        self.mainWindowModel?.isMainWindowHidden = false
    }

    @discardableResult
    func revealMainWindow(activating: Bool) -> Bool {
        guard let window = self.primaryWindow else { return false }
        MainWindowLayout.configure(window)
        self.mainWindowModel?.isMainWindowHidden = false
        if activating || !window.isVisible {
            window.makeKeyAndOrderFront(nil)
        }
        if activating {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        return true
    }

    func hideMainWindow() {
        self.mainWindowModel?.isMainWindowHidden = true
        self.primaryWindow?.orderOut(nil)
        self.trimMemoryForPressure()
    }

    func applicationDockMenu(_: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(self.dockItem("Play/Pause", #selector(self.dockMenuPlayPause)))
        menu.addItem(self.dockItem("Next Track", #selector(self.dockMenuNext)))
        menu.addItem(self.dockItem("Previous Track", #selector(self.dockMenuPrevious)))
        menu.addItem(.separator())
        let canLike = self.playerService?.library.canPerformAccountMutation == true
        let isLiked = canLike && self.playerService?.currentTrackLikeStatus == .like
        let like = self.dockItem(isLiked ? String(localized: "Unlike") : String(localized: "Like"), #selector(self.dockMenuToggleLike))
        like.isEnabled = canLike && self.playerService?.currentTrack != nil
        menu.addItem(like)
        return menu
    }

    private func deliverPendingURLs() {
        guard let urlHandler, !self.pendingURLs.isEmpty else { return }
        let urls = self.pendingURLs
        self.pendingURLs = []
        urls.forEach(urlHandler)
    }

    private var primaryWindow: NSWindow? {
        self.mainWindow ?? NSApplication.shared.windows.first { MainWindowLayout.isPrimaryWindow($0) && !Self.isAuxiliary($0) }
    }

    private static func isAuxiliary(_ window: NSWindow) -> Bool {
        AccessibilityID.isAuxiliaryPlayerWindowIdentifier(window.identifier?.rawValue)
    }

    private func revealMiniPlayer() -> Bool {
        guard let player = self.playerService, player.isMiniPlayerVisible, player.miniPlayerMode == .switchFromMainWindow
        else { return false }
        if #available(macOS 26.0, *) {
            MiniPlayerWindowController.shared.orderFrontIfVisible()
        }
        return true
    }

    private func dockItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func systemWillSleep(_: Notification) {
        if self.playerService?.isPlaying == true {
            NativeMusicPlayer.shared.pause()
        }
    }

    @objc private func systemDidWake(_: Notification) {
        guard !UITestConfig.isRunningUnitTests else { return }
        Task {
            guard await NativeCookieStore.shared.getSAPISID() != nil else { return }
            _ = await NativeCookieStore.shared.rotateCookiesIfNeeded(
                using: APISessionConfiguration.sharedSession
            )
        }
    }

    @objc private func dockMenuPlayPause() {
        Task { await self.playerService?.playPause() }
    }

    @objc private func dockMenuNext() {
        Task { await self.playerService?.next() }
    }

    @objc private func dockMenuPrevious() {
        Task { await self.playerService?.previous() }
    }

    @objc private func dockMenuToggleLike() {
        self.playerService?.likeCurrentTrack()
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner])
    }
}
