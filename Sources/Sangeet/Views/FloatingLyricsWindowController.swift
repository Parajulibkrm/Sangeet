import AppKit
import SwiftUI

private final class FloatingLyricsPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
@Observable
final class FloatingLyricsWindowController: NSObject, NSWindowDelegate {
    static let shared = FloatingLyricsWindowController()

    private static let frameDefaultsKey = "floatingLyricsFrame"
    private static let defaultSize = NSSize(width: 360, height: 340)
    private static let minSize = NSSize(width: 260, height: 140)
    private static let maxSize = NSSize(width: 960, height: 820)

    private(set) var isVisible: Bool = false

    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var hostingView: NSHostingView<FloatingLyricsPillView>?
    @ObservationIgnored private(set) var syncedLyricsService = SyncedLyricsService()
    @ObservationIgnored private var pollLeaseAcquired = false

    func toggle(playerService: PlayerService) {
        if self.isVisible {
            self.hide()
        } else {
            self.show(playerService: playerService)
        }
    }

    func show(playerService: PlayerService) {
        let panel = self.panel ?? self.makePanel(playerService: playerService)
        self.hostingView?.rootView = FloatingLyricsPillView(
            playerService: playerService,
            syncedLyricsService: self.syncedLyricsService,
            onClose: { [weak self] in self?.hide() },
            onSyncLevel: { [weak self] in self?.syncWindowLevel() },
            onResetFrame: { [weak self] in self?.resetFrame() }
        )
        self.syncWindowLevel()
        if !self.pollLeaseAcquired {
            LyricsPollLease.acquire()
            self.pollLeaseAcquired = true
        }
        self.isVisible = true
        panel.orderFrontRegardless()
    }

    func hide() {
        guard let panel else {
            self.isVisible = false
            return
        }
        self.saveFrame(panel.frame)
        panel.orderOut(nil)
        panel.delegate = nil
        panel.contentView = nil
        self.panel = nil
        self.hostingView = nil
        self.isVisible = false
        if self.pollLeaseAcquired {
            LyricsPollLease.release()
            self.pollLeaseAcquired = false
        }
    }

    func syncWindowLevel() {
        guard let panel else { return }
        panel.level = SettingsManager.shared.floatingLyricsOnTop ? .floating : .normal
    }

    func resetFrame() {
        guard let panel else { return }
        UserDefaults.standard.removeObject(forKey: Self.frameDefaultsKey)
        self.placeAtDefaultOrigin(panel)
    }

    // MARK: - NSWindowDelegate

    func windowWillMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.panel else { return }
        self.saveFrame(window.frame)
    }

    func windowDidMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.panel else { return }
        self.saveFrame(window.frame)
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.panel else { return }
        self.saveFrame(window.frame)
    }

    // MARK: - Panel

    private func makePanel(playerService: PlayerService) -> NSPanel {
        let hostingView = NSHostingView(rootView: FloatingLyricsPillView(
            playerService: playerService,
            syncedLyricsService: self.syncedLyricsService,
            onClose: { [weak self] in self?.hide() },
            onSyncLevel: { [weak self] in self?.syncWindowLevel() },
            onResetFrame: { [weak self] in self?.resetFrame() }
        ))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        self.hostingView = hostingView

        let panel = FloatingLyricsPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.nonactivatingPanel, .borderless, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.minSize
        panel.maxSize = Self.maxSize
        panel.contentMinSize = Self.minSize
        panel.contentMaxSize = Self.maxSize
        panel.level = SettingsManager.shared.floatingLyricsOnTop ? .floating : .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.delegate = self
        self.restoreFrame(panel)
        self.panel = panel
        return panel
    }

    private func restoreFrame(_ panel: NSPanel) {
        if let savedFrame = UserDefaults.standard.string(forKey: Self.frameDefaultsKey) {
            let frame = NSRectFromString(savedFrame)
            if frame.width >= Self.minSize.width,
               frame.height >= Self.minSize.height,
               self.screen(containing: frame)?.visibleFrame.intersects(frame) == true
            {
                panel.setFrame(frame, display: true)
                return
            }
        }
        self.placeAtDefaultOrigin(panel)
    }

    private func placeAtDefaultOrigin(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visibleFrame = screen.visibleFrame
        let origin = NSPoint(
            x: visibleFrame.maxX - Self.defaultSize.width - 32,
            y: visibleFrame.minY + 32
        )
        panel.setFrame(NSRect(origin: origin, size: Self.defaultSize), display: true)
    }

    private func screen(containing frame: NSRect) -> NSScreen? {
        NSScreen.screens.first { $0.visibleFrame.intersects(frame) }
    }

    private func saveFrame(_ frame: NSRect) {
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.frameDefaultsKey)
    }
}

struct FloatingLyricsPillView: View {
    let playerService: PlayerService
    let syncedLyricsService: SyncedLyricsService
    var onClose: () -> Void
    var onSyncLevel: () -> Void = {}
    var onResetFrame: () -> Void = {}

    @State private var settings = SettingsManager.shared
    @State private var isHovering = false
    @State private var showAppearancePopover = false

    private let cornerRadius: CGFloat = 22

    private var showsChrome: Bool {
        self.isHovering || self.showAppearancePopover
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: self.cornerRadius, style: .continuous)

        GeometryReader { proxy in
            ZStack(alignment: .top) {
                self.surfaceBackground(shape: shape)
                    .overlay {
                        // Inset slightly from edges so macOS native edge/corner resize always wins.
                        WindowDragHandle()
                            .padding(8)
                    }

                self.lyricsBody(height: proxy.size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .mask(self.verticalEdgeFadeMask)

                self.hoverToolbar
                    .padding(.top, 10)
                    .padding(.horizontal, 12)
                    .opacity(self.showsChrome ? 1 : 0)
                    .allowsHitTesting(self.showsChrome)
                    .animation(.easeOut(duration: 0.16), value: self.showsChrome)

                if self.showsChrome {
                    self.resizeCornerHint
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipShape(shape)
            .overlay {
                shape.stroke(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28 * self.borderStrength),
                            Color.white.opacity(0.08 * self.borderStrength),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
            }
            .environment(\.colorScheme, .dark)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { self.isHovering = $0 }
        .task(id: self.playerService.currentTrack?.videoId) {
            await self.loadLyricsForCurrentTrack()
        }
        .onChange(of: self.syncedLyricsService.currentLyrics) { _, result in
            self.startPollingIfSynced(result)
        }
        .onAppear {
            self.startPollingIfSynced(self.syncedLyricsService.currentLyrics)
        }
        .accessibilityLabel(String(localized: "Floating Lyrics"))
    }

    private var borderStrength: Double {
        let bg = self.settings.floatingLyricsOpacity
        return self.showsChrome ? max(0.55, bg) : max(0.08, bg)
    }

    @ViewBuilder
    private func surfaceBackground(shape: RoundedRectangle) -> some View {
        let bgOpacity = self.settings.floatingLyricsOpacity
        ZStack {
            if bgOpacity > 0.02 {
                shape
                    .fill(.ultraThinMaterial)
                    .opacity(min(1.0, bgOpacity * 1.15))
            }

            if self.settings.floatingLyricsAmbientGlow,
               bgOpacity > 0.05,
               let artworkURL = self.playerService.currentTrack?.thumbnailURL
            {
                CachedAsyncImage(url: artworkURL, targetSize: CGSize(width: 160, height: 160)) { image in
                    image
                        .resizable()
                        .scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .blur(radius: 42)
                .saturation(1.35)
                .opacity(0.28 * bgOpacity)
                .allowsHitTesting(false)
            }

            shape
                .fill(Color.black.opacity(0.68 * bgOpacity))

            if bgOpacity > 0.04 {
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.09 * bgOpacity),
                        Color.clear,
                        Color.black.opacity(0.16 * bgOpacity),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
        }
        .clipShape(shape)
    }

    private var verticalEdgeFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.0),
                .init(color: .black, location: 0.14),
                .init(color: .black, location: 0.86),
                .init(color: .clear, location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    @ViewBuilder
    private func lyricsBody(height: CGFloat) -> some View {
        if let track = self.playerService.currentTrack {
            switch self.syncedLyricsService.currentLyrics {
            case let .synced(synced) where !synced.isEmpty:
                let activeIndex = self.activeLineIndex(in: synced)
                SyncedLyricsDisplayView(
                    lyrics: synced,
                    currentLineIndex: activeIndex,
                    displayTimeMs: self.effectiveDisplayTimeMs,
                    fontScale: self.settings.floatingLyricsFontScale,
                    textOpacity: self.settings.floatingLyricsTextOpacity,
                    verticalPadding: max(44, height * 0.36),
                    horizontalPadding: 22,
                    showsRomanization: self.settings.romanizationEnabled,
                    onSeek: { timeMs in
                        Task { await self.playerService.seek(to: Double(timeMs) / 1000.0) }
                    }
                )
            case let .plain(plain) where plain.isAvailable:
                ScrollView {
                    Text(plain.text)
                        .font(.system(size: 16 * self.settings.floatingLyricsFontScale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9 * self.settings.floatingLyricsTextOpacity))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 36)
                }
                .scrollIndicators(.hidden)
            default:
                VStack(spacing: 6) {
                    Image(systemName: "music.note")
                        .font(.system(size: 18 * self.settings.floatingLyricsFontScale, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(self.fallbackText(for: track))
                        .font(.system(size: 15 * self.settings.floatingLyricsFontScale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82 * self.settings.floatingLyricsTextOpacity))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                .padding(.horizontal, 24)
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
                Text(String(localized: "No Song Playing"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var hoverToolbar: some View {
        HStack(spacing: 6) {
            Button {
                Task { await self.playerService.playPause() }
            } label: {
                Image(systemName: self.playerService.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))

            if let track = self.playerService.currentTrack {
                Text(track.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay { WindowDragHandle() }
            } else {
                Spacer()
                    .frame(height: 20)
                    .overlay { WindowDragHandle() }
            }

            Button {
                HapticService.toggle()
                self.settings.floatingLyricsOnTop.toggle()
                self.onSyncLevel()
            } label: {
                Image(systemName: self.settings.floatingLyricsOnTop ? "pin.fill" : "pin")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(self.settings.floatingLyricsOnTop ? PackageResourceLookup.brandAccent : .white.opacity(0.85))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(self.settings.floatingLyricsOnTop ? String(localized: "Unpin from Top") : String(localized: "Pin on Top"))

            Button {
                self.showAppearancePopover.toggle()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(self.showAppearancePopover ? PackageResourceLookup.brandAccent : .white.opacity(0.85))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Lyrics Appearance"))
            .popover(isPresented: self.$showAppearancePopover, arrowEdge: .top) {
                self.appearancePopover
            }

            Button(action: self.onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Hide Floating Lyrics"))
            .accessibilityLabel(String(localized: "Hide Floating Lyrics"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.42), in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.6)
        }
    }

    private var appearancePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(String(localized: "Floating Lyrics"))
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(localized: "Background Opacity"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((self.settings.floatingLyricsOpacity * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: self.$settings.floatingLyricsOpacity, in: 0.0 ... 1.0)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(localized: "Text Opacity"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((self.settings.floatingLyricsTextOpacity * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: self.$settings.floatingLyricsTextOpacity, in: 0.35 ... 1.0)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(localized: "Text Size"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int((self.settings.floatingLyricsFontScale * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: self.$settings.floatingLyricsFontScale, in: 0.65 ... 1.6)
            }

            Toggle(String(localized: "Album Art Glow"), isOn: self.$settings.floatingLyricsAmbientGlow)
                .font(.caption)
            Toggle(String(localized: "Romanize Lyrics"), isOn: self.$settings.romanizationEnabled)
                .font(.caption)

            Divider()

            HStack {
                Button(String(localized: "Reset Defaults")) {
                    self.settings.floatingLyricsOpacity = 0.78
                    self.settings.floatingLyricsTextOpacity = 1.0
                    self.settings.floatingLyricsFontScale = 1.0
                    self.settings.floatingLyricsAmbientGlow = true
                    self.settings.floatingLyricsOnTop = true
                    self.onSyncLevel()
                    self.onResetFrame()
                }
                .font(.caption)
                .buttonStyle(.borderless)

                Spacer()

                Button(String(localized: "Done")) {
                    self.showAppearancePopover = false
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 248)
    }

    private var resizeCornerHint: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.38))
                    .padding(8)
            }
        }
        .allowsHitTesting(false)
    }

    private var effectiveDisplayTimeMs: Int {
        let progressMs = self.playerService.progress.isFinite
            ? Int(max(0, self.playerService.progress) * 1000)
            : 0
        return self.playerService.currentLyricsDisplayTimeMs ?? progressMs
    }

    private func activeLineIndex(in synced: SyncedLyrics) -> Int? {
        guard !synced.lines.isEmpty else { return nil }
        let timeMs = self.effectiveDisplayTimeMs

        var low = 0
        var high = synced.lines.count
        while low < high {
            let mid = (low + high) / 2
            if synced.lines[mid].timeInMs <= timeMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let index = low - 1
        return index >= 0 ? index : 0
    }

    private func fallbackText(for track: Song) -> String {
        let artist = track.artistsDisplay
        return artist.isEmpty ? "♪ \(track.title)" : "♪ \(track.title) — \(artist)"
    }

    private func loadLyricsForCurrentTrack() async {
        guard let track = self.playerService.currentTrack else { return }
        if let client = self.playerService.ytMusicClient {
            await self.syncedLyricsService.load(track, client: client)
        } else {
            await self.syncedLyricsService.fetchLyrics(for: LyricsSearchInfo(
                title: track.title,
                artist: track.artistsDisplay,
                album: track.album?.title,
                duration: track.duration,
                videoId: track.videoId
            ))
        }
    }

    private func startPollingIfSynced(_ result: LyricResult) {
        // Lease is held by FloatingLyricsWindowController; never stop the shared
        // poll here, as another lyrics surface may still depend on it.
        guard case let .synced(synced) = result else { return }
        NativeMusicPlayer.shared.startLyricsPoll(lineRanges: synced.bridgeLineRanges)
    }
}
