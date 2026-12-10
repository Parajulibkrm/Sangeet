import AppKit
import SwiftUI

@MainActor
@Observable
final class FloatingLyricsWindowController: NSObject, NSWindowDelegate {
    static let shared = FloatingLyricsWindowController()

    private static let frameDefaultsKey = "floatingLyricsFrame"
    private static let defaultSize = NSSize(width: 480, height: 104)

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
            onClose: { [weak self] in self?.hide() }
        )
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
        self.isVisible = false
        if self.pollLeaseAcquired {
            LyricsPollLease.release()
            self.pollLeaseAcquired = false
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillMove(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.panel else { return }
        self.saveFrame(window.frame)
    }

    // MARK: - Panel

    private func makePanel(playerService: PlayerService) -> NSPanel {
        let hostingView = NSHostingView(rootView: FloatingLyricsPillView(
            playerService: playerService,
            syncedLyricsService: self.syncedLyricsService,
            onClose: { [weak self] in self?.hide() }
        ))
        hostingView.sizingOptions = []
        hostingView.safeAreaRegions = []
        self.hostingView = hostingView

        let panel = NSPanel(
            contentRect: NSRect(
                origin: .zero,
                size: Self.defaultSize
            ),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.isReleasedWhenClosed = false
        panel.level = .floating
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
            if !frame.isEmpty, self.screen(containing: frame)?.visibleFrame.intersects(frame) == true {
                panel.setFrame(frame, display: true)
                return
            }
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visibleFrame = screen.visibleFrame
        let origin = NSPoint(
            x: visibleFrame.midX - panel.frame.width / 2,
            y: visibleFrame.minY + 24
        )
        panel.setFrameOrigin(origin)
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

    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            self.content
            self.playPauseButton
                .frame(maxWidth: .infinity, alignment: .leading)
            self.closeButton
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(minWidth: 320, idealWidth: 480, maxWidth: 560)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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

    @ViewBuilder
    private var content: some View {
        if let track = self.playerService.currentTrack {
            switch self.syncedLyricsService.currentLyrics {
            case let .synced(synced) where !synced.isEmpty:
                self.syncedContent(synced)
            default:
                Text(self.fallbackText(for: track))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
        } else {
            Text(String(localized: "No Song Playing"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func syncedContent(_ synced: SyncedLyrics) -> some View {
        let activeIndex = self.activeLineIndex(in: synced)
        let currentLine = activeIndex.map { synced.lines[$0] }
        let nextLine = activeIndex.flatMap { synced.lines.indices.contains($0 + 1) ? synced.lines[$0 + 1] : nil }

        VStack(spacing: 4) {
            Text(currentLine?.text.isEmpty == false ? currentLine!.text : "♪")
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .id(currentLine?.id)
                .transition(.opacity)

            if let nextLine, !nextLine.text.isEmpty {
                Text(nextLine.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .id("next-\(nextLine.id.uuidString)")
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: activeIndex)
    }

    private func activeLineIndex(in synced: SyncedLyrics) -> Int? {
        guard !synced.lines.isEmpty else { return nil }
        let progressMs = self.playerService.progress.isFinite
            ? Int(max(0, self.playerService.progress) * 1000)
            : 0
        let timeMs = self.playerService.currentLyricsDisplayTimeMs ?? progressMs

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

    private var closeButton: some View {
        Button(action: self.onClose) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .opacity(self.isHovering ? 1 : 0)
        .allowsHitTesting(self.isHovering)
        .help(String(localized: "Hide Floating Lyrics"))
        .accessibilityLabel(String(localized: "Hide Floating Lyrics"))
    }

    private var playPauseButton: some View {
        Button {
            Task { await self.playerService.playPause() }
        } label: {
            Image(systemName: self.playerService.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(self.isHovering ? 1 : 0)
        .allowsHitTesting(self.isHovering)
        .help(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
        .accessibilityLabel(self.playerService.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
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
