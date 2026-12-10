import SwiftUI

struct SongContextMenu: View {
    let song: Song
    var queueEntryID: UUID?
    let client: (any YTMusicClientProtocol)?
    var play: (() -> Void)?
    var libraryToggle: SongLibraryToggle?
    var showsGoToArtist = true
    var showsGoToAlbum = true
    var navigate: ContextMenuNavigate?

    @Environment(PlayerService.self) private var playerService
    @Environment(SongLikeStatusManager.self) private var likeStatusManager
    @Environment(AuthService.self) private var authService
    @Environment(TrackDownloadManager.self) private var injectedDownloadManager: TrackDownloadManager?

    private var downloadManager: TrackDownloadManager {
        self.injectedDownloadManager ?? TrackDownloadManager.shared
    }

    var body: some View {
        if let play {
            Button(action: play) {
                Label(String(localized: "Play"), systemImage: "play.fill")
            }
            Divider()
        }
        if self.authService.hasPersonalAccount {
            FavoritesContextMenu(item: .song(self.song))
            self.ratingButtons
            Divider()
        }
        Button {
            let intent = self.playerService.beginMusicPlaybackIntent()
            Task { await self.playerService.startRadio(song: self.song, queueEntryID: self.queueEntryID, intent: intent) }
        } label: {
            Label(String(localized: "Start Radio"), systemImage: "dot.radiowaves.left.and.right")
        }
        if self.authService.hasPersonalAccount {
            self.libraryButton
        }
        self.downloadButton
        if let client {
            AddToPlaylistContextMenu(song: self.song, client: client)
        }
        Divider()
        ShareContextMenu.menuItem(for: .song(self.song))
        Divider()
        QueueContextMenuButtons(song: self.song, playerService: self.playerService)
        self.goToItems
    }

    @ViewBuilder
    private var ratingButtons: some View {
        let status = self.likeStatusManager.status(for: self.song) ?? .indifferent
        if status == .like {
            self.rateButton(String(localized: "Unlike"), "hand.thumbsup.fill", .indifferent)
        } else {
            self.rateButton(String(localized: "Like"), "hand.thumbsup", .like)
            if status == .dislike {
                self.rateButton(String(localized: "Remove Dislike"), "hand.thumbsdown.fill", .indifferent)
            } else {
                self.rateButton(String(localized: "Dislike"), "hand.thumbsdown", .dislike)
            }
        }
    }

    private func rateButton(_ title: String, _ systemImage: String, _ status: LikeStatus) -> some View {
        Button {
            self.likeStatusManager.enqueueRating(self.song, status: status)
        } label: {
            Label(title, systemImage: systemImage)
        }
    }

    @ViewBuilder
    private var downloadButton: some View {
        if self.downloadManager.isDownloaded(self.song.videoId) {
            Button(role: .destructive) {
                self.downloadManager.removeDownload(videoId: self.song.videoId)
            } label: {
                Label(String(localized: "Remove Download"), systemImage: "trash")
            }
        } else if let state = self.downloadManager.activeDownloads[self.song.videoId], state == .queued || isDownloading(state) {
            Button {
                self.downloadManager.cancelDownload(videoId: self.song.videoId)
            } label: {
                Label(String(localized: "Cancel Download"), systemImage: "xmark.circle")
            }
        } else {
            Button {
                self.downloadManager.download(self.song)
            } label: {
                Label(String(localized: "Download for Offline"), systemImage: "arrow.down.circle")
            }
        }
    }

    private func isDownloading(_ state: DownloadState) -> Bool {
        if case .downloading = state { return true }
        return false
    }

    private var libraryButton: some View {
        let isInLibrary = self.libraryToggle?.isInLibrary ?? false
        return Button {
            if let libraryToggle {
                libraryToggle.toggle()
            } else {
                self.playerService.library.addToLibrary(song: self.song)
            }
        } label: {
            Label(
                isInLibrary ? String(localized: "Remove from Library") : String(localized: "Add to Library"),
                systemImage: isInLibrary ? "minus.circle" : "plus.circle"
            )
        }
    }

    @ViewBuilder
    private var goToItems: some View {
        let artist = self.showsGoToArtist ? self.song.artists.first(where: \.hasNavigableId) : nil
        let album = self.showsGoToAlbum ? self.song.album.flatMap { $0.hasNavigableId ? $0 : nil } : nil
        if artist != nil || album != nil {
            Divider()
        }
        if let artist {
            ContextMenuNavigationButton(
                value: artist,
                title: String(localized: "Go to Artist"),
                systemImage: "person",
                navigate: self.navigate
            )
        }
        if let album {
            ContextMenuNavigationButton(
                value: album.detailPlaylist(fallbackThumbnailURL: self.song.thumbnailURL),
                title: String(localized: "Go to Album"),
                systemImage: "square.stack",
                navigate: self.navigate
            )
        }
    }
}
