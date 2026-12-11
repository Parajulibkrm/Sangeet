import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import os

/// Observable mirror of `NativeYouTubePlayer.isAudioOnlyMode` so SwiftUI
/// views can react to YouTube audio-only mode without observing the
/// player itself (which is not `@Observable`).
@MainActor
@Observable
final class YouTubeAudioOnlyState {
    static let shared = YouTubeAudioOnlyState()

    var isEnabled = false
}

/// Native `AVPlayer`-backed implementation of `YouTubeWatchPlaybackControlling`.
///
/// Replaces the WebKit watch player: streams are resolved by
/// `VideoStreamResolver` (VISIONOS HLS), played directly, and state is
/// pushed into `YouTubePlayerService.playback` as `YouTubePlaybackUpdate`s
/// on the native clock. AirPlay is handled natively by `AVRoutePickerView`.
@MainActor
final class NativeYouTubePlayer: NSObject, YouTubeWatchPlaybackControlling {
    static let shared = NativeYouTubePlayer()

    enum InternalFailure: Error {
        case readyTimeout
    }

    // MARK: - Public surface

    let avPlayer = AVPlayer()
    weak var activeSurfaceView: NSView?

    // MARK: - State

    private weak var playerService: YouTubePlayerService?
    private var usesCookieFreeDataStore = false

    private var loadTask: Task<Void, Never>?
    private var isLoadInFlight = false
    private var currentVideoId: String?
    private var currentStream: ResolvedVideoStream?
    private var loadFailed = false

    private var volumeLevel: Double = 1
    private var playbackRateLevel: Double = 1
    private var currentQuality = "auto"
    private var activeCaptionLanguageCode: String?
    private var activeAudioTrackID: String?

    private(set) var isAudioOnlyMode: Bool = false

    private var sponsorBlockSegments: [SponsorBlockSegment] = []
    private var skippedSegmentUUIDs: Set<String> = []
    private var sponsorBlockTask: Task<Void, Never>?

    private var pendingRecoverySeekToken: UUID?
    private var reportedPlaybackStart = false
    private var lastWatchtimeReportAt: Date?

    private var periodicObserver: Any?
    private var itemStatusObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []

    override init() {
        super.init()
        self.installPeriodicObserver()
        self.installNotifications()
    }

    // MARK: - YouTubeWatchPlaybackControlling

    func prepare(webKitManager: WebKitManager, playerService: YouTubePlayerService, usesCookieFreeDataStore: Bool) {
        // `webKitManager` is only the typealias for the cookie store; auth is
        // read natively from `NativeCookieStore` (see `makeAuthProvider`).
        _ = webKitManager
        self.playerService = playerService
        self.usesCookieFreeDataStore = usesCookieFreeDataStore
    }

    func load(videoId: String, resumeAt seconds: Double?) {
        self.installPeriodicObserver()
        self.installNotifications()

        if let previous = self.currentStream, previous.videoId != videoId {
            self.stopReporting(videoId: previous.videoId)
        }
        self.loadTask?.cancel()
        self.resetSponsorBlockState()
        self.pendingRecoverySeekToken = nil
        self.currentVideoId = videoId
        self.currentStream = nil
        self.loadFailed = false
        self.reportedPlaybackStart = false
        self.lastWatchtimeReportAt = nil
        self.currentQuality = "auto"
        self.activeCaptionLanguageCode = nil
        self.activeAudioTrackID = nil

        self.loadTask = Task { [weak self] in
            await self?.performLoad(videoId: videoId, resumeAt: seconds)
        }
    }

    func cancelPendingLoad() -> Bool {
        guard self.isLoadInFlight, self.loadTask != nil else { return false }
        self.loadTask?.cancel()
        self.loadTask = nil
        return true
    }

    func play() {
        self.avPlayer.volume = Float(min(max(self.volumeLevel, 0), 1))
        self.avPlayer.defaultRate = Float(self.playbackRateLevel)
        self.avPlayer.play()
        self.reportPlaybackStartIfNeeded()
        self.emitUpdate()
    }

    func pause() {
        self.avPlayer.pause()
        self.reportWatchtimeNow()
        self.emitUpdate()
    }

    func seek(to time: Double) {
        let clamped = max(0, time)
        self.avPlayer.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        self.emitUpdate()
    }

    func seekWithRecovery(to seconds: Double, videoId: String) {
        let token = UUID()
        self.pendingRecoverySeekToken = token
        let target = max(0, seconds)
        self.avPlayer.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.pendingRecoverySeekToken == token else { return }
                self.pendingRecoverySeekToken = nil
                if finished {
                    self.playerService?.playback.seekSettled(videoId: videoId, target: target)
                }
                self.emitUpdate()
            }
        }
    }

    func cancelPendingRecoverySeek() {
        self.pendingRecoverySeekToken = nil
    }

    func setVolume(_ volume: Double) {
        self.volumeLevel = min(max(volume, 0), 1)
        self.avPlayer.volume = Float(self.volumeLevel)
    }

    func setPlaybackRate(_ rate: Double) {
        self.playbackRateLevel = min(max(rate, 0.25), 2.0)
        self.avPlayer.defaultRate = Float(self.playbackRateLevel)
        if self.avPlayer.rate != 0 {
            self.avPlayer.rate = Float(self.playbackRateLevel)
        }
    }

    func showAirPlayPicker(at _: CGPoint?) {
        // No-op: AirPlay is handled natively by AVRoutePickerView.
    }

    func mediaOptions() async -> YouTubeMediaOptions {
        guard let stream = self.currentStream else { return YouTubeMediaOptions() }
        var options = YouTubeMediaOptions(
            captionTracks: stream.captionTracks,
            activeCaptionLanguageCode: self.activeCaptionLanguageCode,
            qualityLevels: stream.qualityLevels,
            currentQuality: self.currentQuality,
            audioTracks: stream.audioTracks,
            activeAudioTrackID: self.activeAudioTrackID ?? stream.activeAudioTrackID
        )
        if !options.qualityLevels.contains("auto") {
            options.qualityLevels.append("auto")
        }

        // Cross-check the asset's media-selection groups: the currently
        // selected legible/audible options win for the active track, and
        // tracks the player response didn't name are synthesized from them.
        if let item = self.avPlayer.currentItem {
            let asset = item.asset
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                if let selected {
                    let tag = selected.extendedLanguageTag ?? ""
                    if let match = options.captionTracks.first(where: {
                        let code = $0.languageCode.lowercased()
                        return !tag.isEmpty && (tag.lowercased().hasPrefix(code) || code.hasPrefix(tag.lowercased()))
                    }) {
                        options.activeCaptionLanguageCode = match.languageCode
                    }
                }
                if options.captionTracks.isEmpty {
                    options.captionTracks = group.options.map {
                        let code = $0.extendedLanguageTag ?? $0.displayName
                        return YouTubeCaptionTrack(languageCode: code, displayName: $0.displayName)
                    }
                }
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
                let selected = item.currentMediaSelection.selectedMediaOption(in: group)
                if options.audioTracks.isEmpty {
                    options.audioTracks = group.options.enumerated().map { index, option in
                        YouTubeAudioTrack(
                            id: option.extendedLanguageTag ?? option.displayName,
                            displayName: option.displayName,
                            isOriginal: selected === option || index == 0,
                            isAutoDubbed: false
                        )
                    }
                    if let selected {
                        options.activeAudioTrackID = selected.extendedLanguageTag ?? selected.displayName
                    }
                } else if let selected, let match = Self.matchingAudioTrack(
                    selected: AudibleOptionDescriptor(
                        extendedLanguageTag: selected.extendedLanguageTag,
                        displayName: selected.displayName
                    ),
                    tracks: options.audioTracks
                ) {
                    options.activeAudioTrackID = match.id
                }
            }
        }
        return options
    }

    func setCaptionTrack(languageCode: String?) {
        self.activeCaptionLanguageCode = languageCode
        guard let item = self.avPlayer.currentItem else { return }
        let asset = item.asset
        Task { @MainActor [weak self] in
            guard self != nil, let group = try? await asset.loadMediaSelectionGroup(for: .legible) else { return }
            guard let languageCode else {
                item.select(nil, in: group)
                return
            }
            let wanted = languageCode.lowercased()
            let option = group.options.first { option in
                let tag = (option.extendedLanguageTag ?? "").lowercased()
                return tag.hasPrefix(wanted) || wanted.hasPrefix(tag) && !tag.isEmpty
                    || option.displayName.lowercased().contains(wanted)
            }
            item.select(option, in: group)
        }
    }

    func setQualityLevel(_ level: String) {
        self.currentQuality = level
        if self.isAudioOnlyMode {
            self.applyAudioOnlyMode(to: self.avPlayer.currentItem)
        } else {
            self.avPlayer.currentItem?.preferredMaximumResolution =
                VideoStreamResolver.maxResolution(forQualityLevel: level)
        }
    }

    func setAudioOnlyMode(_ enabled: Bool) {
        self.isAudioOnlyMode = enabled
        YouTubeAudioOnlyState.shared.isEnabled = enabled
        self.applyAudioOnlyMode(to: self.avPlayer.currentItem)
    }

    private func applyAudioOnlyMode(to item: AVPlayerItem?) {
        guard let item else { return }
        if self.isAudioOnlyMode {
            for track in item.tracks where track.assetTrack?.mediaType == .video {
                track.isEnabled = false
            }
            item.preferredMaximumResolution = CGSize(width: 1, height: 1)
            item.preferredPeakBitRate = 160_000
        } else {
            for track in item.tracks where track.assetTrack?.mediaType == .video {
                track.isEnabled = true
            }
            item.preferredPeakBitRate = 0
            item.preferredMaximumResolution = VideoStreamResolver.maxResolution(
                forQualityLevel: self.currentQuality
            )
        }
    }

    func setAudioTrack(id: String) {
        self.activeAudioTrackID = id
        guard let item = self.avPlayer.currentItem else { return }
        let asset = item.asset
        let tracks = self.currentStream?.audioTracks ?? []
        Task { @MainActor [weak self] in
            guard let self, self.activeAudioTrackID == id, self.avPlayer.currentItem === item,
                  let group = try? await asset.loadMediaSelectionGroup(for: .audible)
            else { return }
            let descriptors = group.options.map {
                AudibleOptionDescriptor(
                    extendedLanguageTag: $0.extendedLanguageTag,
                    displayName: $0.displayName
                )
            }
            if let index = Self.bestMatchingAudibleIndex(for: id, tracks: tracks, in: descriptors),
               group.options.indices.contains(index)
            {
                item.select(group.options[index], in: group)
            } else if tracks.count == 1, let first = group.options.first {
                item.select(first, in: group)
            }
        }
    }

    func storyboardSpec(expectedVideoId: String?) async -> String? {
        guard expectedVideoId == nil || expectedVideoId == self.currentVideoId else { return nil }
        return self.currentStream?.storyboardSpec
    }

    func tearDown() {
        self.loadTask?.cancel()
        self.loadTask = nil
        self.resetSponsorBlockState()
        self.isLoadInFlight = false
        self.pendingRecoverySeekToken = nil

        if let videoId = self.currentStream?.videoId {
            self.stopReporting(videoId: videoId)
        }

        self.avPlayer.pause()
        self.avPlayer.replaceCurrentItem(with: nil)
        if let periodicObserver = self.periodicObserver {
            self.avPlayer.removeTimeObserver(periodicObserver)
            self.periodicObserver = nil
        }
        self.itemStatusObservation?.invalidate()
        self.itemStatusObservation = nil
        for token in self.notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        self.notificationTokens = []

        self.currentVideoId = nil
        self.currentStream = nil
        self.loadFailed = false
        self.currentQuality = "auto"
        self.activeCaptionLanguageCode = nil
        self.activeAudioTrackID = nil
        self.reportedPlaybackStart = false
        self.lastWatchtimeReportAt = nil
    }

    // MARK: - Loading

    private func performLoad(videoId: String, resumeAt: Double?) async {
        self.isLoadInFlight = true
        defer { self.isLoadInFlight = false }
        do {
            let stream: ResolvedVideoStream
            if self.usesCookieFreeDataStore {
                stream = try await VideoStreamResolver.shared.resolveVideo(
                    videoId: videoId, authProvider: { nil }
                )
            } else {
                stream = try await VideoStreamResolver.shared.resolveVideo(
                    videoId: videoId, authProvider: self.makeAuthProvider()
                )
            }
            guard !Task.isCancelled, self.currentVideoId == videoId else { return }

            self.currentStream = stream
            self.activeAudioTrackID = stream.activeAudioTrackID
            self.loadFailed = false

            if SettingsManager.shared.sponsorBlockEnabled {
                let categories = SettingsManager.shared.sponsorBlockCategories
                self.sponsorBlockTask?.cancel()
                self.sponsorBlockTask = Task { [weak self] in
                    let segments = await SponsorBlockService.shared.segments(for: videoId, categories: categories)
                    guard let self, !Task.isCancelled, self.currentVideoId == videoId else { return }
                    self.sponsorBlockSegments = segments
                }
            }

            var headers = stream.headers
            if headers["User-Agent"] == nil, headers["user-agent"] == nil, !stream.userAgent.isEmpty {
                headers["User-Agent"] = stream.userAgent
            }
            // AVURLAssetHTTPHeaderFieldsKey has no Swift declaration in this SDK;
            // its value is the literal string below (same as NativeMusicPlayer).
            let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            let asset = AVURLAsset(url: stream.streamURL, options: options)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 15
            item.canUseNetworkResourcesForLiveStreamingWhilePaused = false
            item.preferredMaximumResolution = VideoStreamResolver.maxResolution(
                forQualityLevel: self.currentQuality
            )

            self.installItemStatusObservation(item)
            self.avPlayer.replaceCurrentItem(with: item)

            try await self.waitUntilReady(item)
            guard !Task.isCancelled, self.currentVideoId == videoId else { return }

            if let resumeAt, resumeAt > 0.5 {
                _ = await self.avPlayer.seek(to: CMTime(seconds: max(0, resumeAt), preferredTimescale: 600))
                guard !Task.isCancelled, self.currentVideoId == videoId else { return }
            }
            self.avPlayer.volume = Float(min(max(self.volumeLevel, 0), 1))
            self.avPlayer.defaultRate = Float(self.playbackRateLevel)
            self.applyMediaSelections(to: item)

            let wantsPlayback = self.playerService?.playback.intent.wantsPlayback ?? true
            if wantsPlayback {
                self.avPlayer.play()
                self.reportPlaybackStartIfNeeded()
            } else {
                self.avPlayer.pause()
            }
            self.emitUpdate()
        } catch {
            guard !Task.isCancelled, self.currentVideoId == videoId else { return }
            self.loadFailed = true
            DiagnosticsLogger.player.error("NativeYouTubePlayer load failed for \(videoId): \(error.localizedDescription, privacy: .public)")
            self.emitUpdate()
        }
    }

    private func waitUntilReady(_ item: AVPlayerItem) async throws {
        let box = YouTubePlayerItemReadyBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.setContinuation(continuation)
                if box.isFinished { return }
                let observation = Self.observeItemStatusValue(of: item) { status, error in
                    switch status {
                    case .readyToPlay:
                        box.finish(.success(()))
                    case .failed:
                        if let error {
                            box.finish(.failure(error))
                        } else {
                            box.finish(.failure(InternalFailure.readyTimeout))
                        }
                    case .unknown:
                        break
                    @unknown default:
                        break
                    }
                }
                box.setObservation(observation)
                if box.isFinished { return }
                let timeoutTask = Task {
                    try? await Task.sleep(for: .seconds(20))
                    guard !Task.isCancelled else { return }
                    box.finish(.failure(InternalFailure.readyTimeout))
                }
                box.setTimeoutTask(timeoutTask)
            }
        } onCancel: {
            box.finish(.failure(CancellationError()))
        }
    }

    private func applyMediaSelections(to item: AVPlayerItem) {
        if let languageCode = self.activeCaptionLanguageCode {
            self.setCaptionTrack(languageCode: languageCode)
        }
        if let audioTrackID = self.activeAudioTrackID {
            self.setAudioTrack(id: audioTrackID)
        }
        item.preferredMaximumResolution = VideoStreamResolver.maxResolution(
            forQualityLevel: self.currentQuality
        )
        self.applyAudioOnlyMode(to: item)
    }

    private func resetSponsorBlockState() {
        self.sponsorBlockTask?.cancel()
        self.sponsorBlockTask = nil
        self.sponsorBlockSegments = []
        self.skippedSegmentUUIDs = []
    }

    private func makeAuthProvider() -> @Sendable () async -> StreamAuthContext? {
        {
            let material = await NativeCookieStore.shared.authMaterial(for: "youtube.com")
            guard let cookieHeader = material.cookieHeader, !cookieHeader.isEmpty,
                  let sapisid = material.sapisid, !sapisid.isEmpty
            else { return nil }
            return StreamAuthContext(cookieHeader: cookieHeader, sapisid: sapisid, brandId: nil)
        }
    }

    // MARK: - Reporting

    private func reportPlaybackStartIfNeeded() {
        guard !self.reportedPlaybackStart, let stream = self.currentStream else { return }
        self.reportedPlaybackStart = true
        let tracking = stream.tracking
        let duration = self.durationSeconds()
        let videoId = stream.videoId
        let provider = self.makeAuthProvider()
        Task {
            await PlaybackReporter.shared.reportPlaybackStart(
                videoId: videoId,
                tracking: tracking,
                duration: duration,
                authProvider: provider
            )
        }
    }

    private func reportWatchtimeNow() {
        guard let stream = self.currentStream else { return }
        let videoId = stream.videoId
        let position = self.currentSeconds()
        let duration = self.durationSeconds()
        let provider = self.makeAuthProvider()
        Task {
            await PlaybackReporter.shared.reportWatchtime(
                videoId: videoId,
                currentTime: position,
                duration: duration,
                isPlaying: false,
                authProvider: provider
            )
        }
    }

    private func reportWatchtimePeriodic() {
        guard self.avPlayer.rate != 0, let stream = self.currentStream else { return }
        let now = Date()
        if let last = self.lastWatchtimeReportAt, now.timeIntervalSince(last) < 10 {
            return
        }
        self.lastWatchtimeReportAt = now
        let videoId = stream.videoId
        let position = self.currentSeconds()
        let duration = self.durationSeconds()
        let provider = self.makeAuthProvider()
        Task {
            await PlaybackReporter.shared.reportWatchtime(
                videoId: videoId,
                currentTime: position,
                duration: duration,
                isPlaying: true,
                authProvider: provider
            )
        }
    }

    private func stopReporting(videoId: String) {
        Task {
            await PlaybackReporter.shared.stopReporting(videoId: videoId)
        }
    }

    // MARK: - State emission

    private func emitUpdate() {
        guard let videoId = self.currentVideoId else { return }
        let item = self.avPlayer.currentItem
        let update = YouTubePlaybackUpdate(
            isPlaying: self.isPlaying,
            progress: self.currentSeconds(),
            duration: self.durationSeconds(),
            hasReadyMedia: item?.status == .readyToPlay,
            hasMediaError: self.loadFailed || item?.status == .failed,
            videoId: videoId,
            boundVideoId: videoId,
            title: self.currentStream?.title,
            isAd: false,
            isLive: self.currentStream?.isLive ?? false,
            nativePausePending: false,
            eventIssuedAtMilliseconds: nil
        )
        self.playerService?.playback.update(update)
    }

    private var isPlaying: Bool {
        self.avPlayer.rate != 0 || self.avPlayer.timeControlStatus == .playing
    }

    private func currentSeconds() -> TimeInterval {
        let seconds = CMTimeGetSeconds(self.avPlayer.currentTime())
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private func durationSeconds() -> TimeInterval {
        if let item = self.avPlayer.currentItem {
            let duration = CMTimeGetSeconds(item.duration)
            if duration.isFinite, duration > 0 {
                return duration
            }
        }
        if let duration = self.currentStream?.durationSeconds, duration > 0 {
            return duration
        }
        return 0
    }

    struct AudibleOptionDescriptor: Equatable, Sendable {
        let extendedLanguageTag: String?
        let displayName: String
    }

    nonisolated static func languageTag(fromTrackID id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.split(separator: ".", maxSplits: 1).first.map(String.init) ?? trimmed
        return prefix.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    private nonisolated static func baseLanguage(of tag: String) -> String {
        tag.split(separator: "-", maxSplits: 1).first.map(String.init) ?? tag
    }

    private nonisolated static func matchScore(
        targetID: String,
        track: YouTubeAudioTrack?,
        option: AudibleOptionDescriptor
    ) -> Int {
        let targetTag = Self.languageTag(fromTrackID: targetID)
        let targetBase = Self.baseLanguage(of: targetTag)
        let rawIDLowered = targetID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let optionTag = (option.extendedLanguageTag ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let optionBase = Self.baseLanguage(of: optionTag)
        let optionName = option.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trackName = (track?.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var score = 0
        if !targetTag.isEmpty, targetTag == optionTag {
            score = 100
        } else if !rawIDLowered.isEmpty, rawIDLowered == optionTag || rawIDLowered == optionName {
            score = 95
        } else if !trackName.isEmpty, trackName == optionName {
            score = 85
        } else if !targetBase.isEmpty, !optionBase.isEmpty, targetBase == optionBase {
            score = 60
        } else {
            return 0
        }

        if let track {
            let optionIsOriginal = optionName.contains("original")
            let optionIsDubbed = optionName.contains("dubbed") || optionName.contains("auto")
            if track.isOriginal {
                if optionIsOriginal { score += 20 }
                if optionIsDubbed { score -= 10 }
            } else if track.isAutoDubbed {
                if optionIsDubbed { score += 15 }
                if optionIsOriginal { score -= 10 }
            } else {
                if optionIsDubbed { score += 10 }
                if optionIsOriginal { score -= 5 }
            }
        }
        return score
    }

    nonisolated static func bestMatchingAudibleIndex(
        for id: String,
        tracks: [YouTubeAudioTrack],
        in options: [AudibleOptionDescriptor]
    ) -> Int? {
        let track = tracks.first { $0.id == id }
        var bestIndex: Int?
        var bestScore = 0
        for (index, option) in options.enumerated() {
            let score = Self.matchScore(targetID: id, track: track, option: option)
            if score > bestScore {
                bestScore = score
                bestIndex = index
            }
        }
        return bestIndex
    }

    nonisolated static func matchingAudioTrack(
        selected: AudibleOptionDescriptor,
        tracks: [YouTubeAudioTrack]
    ) -> YouTubeAudioTrack? {
        var bestTrack: YouTubeAudioTrack?
        var bestScore = 0
        for track in tracks {
            let score = Self.matchScore(targetID: track.id, track: track, option: selected)
            if score > bestScore {
                bestScore = score
                bestTrack = track
            }
        }
        return bestTrack
    }

    // MARK: - Observers
    //
    // KVO must never be installed directly inside a @MainActor method:
    // Swift 6 infers @MainActor on the KVO closure and AVFoundation fires
    // it on a background thread (`_dispatch_assert_queue_fail`). All KVO
    // goes through these nonisolated static helpers whose @Sendable
    // handlers hop back via `Task { @MainActor in ... }` — the exact
    // pattern used by NativeMusicPlayer.

    private nonisolated static func observeItemStatus(
        of item: AVPlayerItem,
        handler: @escaping @Sendable () -> Void
    ) -> NSKeyValueObservation {
        item.observe(\.status, options: [.initial, .new]) { _, _ in
            handler()
        }
    }

    private nonisolated static func observeItemStatusValue(
        of item: AVPlayerItem,
        handler: @escaping @Sendable (AVPlayerItem.Status, NSError?) -> Void
    ) -> NSKeyValueObservation {
        item.observe(\.status, options: [.initial, .new]) { observedItem, _ in
            let error = observedItem.error.map { $0 as NSError }
            handler(observedItem.status, error)
        }
    }

    private func installItemStatusObservation(_ item: AVPlayerItem) {
        self.itemStatusObservation?.invalidate()
        self.itemStatusObservation = Self.observeItemStatus(of: item) { [weak self, weak item] in
            Task { @MainActor in
                guard let item else { return }
                self?.handleItemStatus(item)
            }
        }
    }

    private func handleItemStatus(_ item: AVPlayerItem) {
        guard item === self.avPlayer.currentItem else { return }
        switch item.status {
        case .failed:
            self.loadFailed = true
            if let error = item.error {
                DiagnosticsLogger.player.warning("NativeYouTubePlayer: item failed: \(String(describing: error))")
            }
            self.emitUpdate()
        case .readyToPlay:
            self.emitUpdate()
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func installPeriodicObserver() {
        if let periodicObserver = self.periodicObserver {
            self.avPlayer.removeTimeObserver(periodicObserver)
            self.periodicObserver = nil
        }
        self.periodicObserver = self.avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(value: 500, timescale: 1000),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePeriodicTick()
            }
        }
    }

    private func handlePeriodicTick() {
        guard self.currentVideoId != nil else { return }

        if SettingsManager.shared.sponsorBlockEnabled, self.avPlayer.rate > 0, !self.sponsorBlockSegments.isEmpty {
            let position = self.currentSeconds()
            if let segment = self.sponsorBlockSegments.first(where: { !self.skippedSegmentUUIDs.contains($0.uuid) && $0.contains(position) }) {
                self.skippedSegmentUUIDs.insert(segment.uuid)
                DiagnosticsLogger.player.warning("YouTube SponsorBlock skipped \(segment.category.rawValue) (\(segment.startTime)s → \(segment.endTime)s)")
                self.seek(to: segment.endTime)
                return
            }
        }

        self.reportWatchtimePeriodic()
        self.emitUpdate()
    }

    private func installNotifications() {
        guard self.notificationTokens.isEmpty else { return }
        let notifications: [(Notification.Name, String)] = [
            (AVPlayerItem.didPlayToEndTimeNotification, "ended"),
            (AVPlayerItem.failedToPlayToEndTimeNotification, "failed"),
        ]
        for (name, kind) in notifications {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let item = notification.object as? AVPlayerItem
                let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                MainActor.assumeIsolated {
                    self?.handleItemNotification(kind: kind, item: item, error: error)
                }
            }
            self.notificationTokens.append(token)
        }
    }

    private func handleItemNotification(kind: String, item: AVPlayerItem?, error: Error?) {
        switch kind {
        case "ended":
            guard let item, item === self.avPlayer.currentItem, let videoId = self.currentVideoId else { return }
            self.reportWatchtimeNow()
            self.emitUpdate()
            _ = self.playerService?.playback.end(
                videoId: videoId,
                eventIssuedAt: YouTubeIntentClock.nowMilliseconds
            )
        case "failed":
            guard let item, item === self.avPlayer.currentItem else { return }
            self.loadFailed = true
            if let error {
                DiagnosticsLogger.player.warning("NativeYouTubePlayer: item failed to play to end: \(String(describing: error))")
            }
            self.emitUpdate()
        default:
            break
        }
    }
}

/// Exactly-once resumption state for `NativeYouTubePlayer.waitUntilReady`.
/// The KVO callback, the 20-second timeout task, and task cancellation can
/// all race to finish the wait; the lock guarantees the checked continuation
/// is resumed exactly once, and that the KVO token and timeout task are
/// cleaned up immediately (including when cleanup wins the race against
/// registration, in which case registration performs the cleanup itself).
private final class YouTubePlayerItemReadyBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var resumed = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?
    private var observation: NSKeyValueObservation?
    private var timeoutTask: Task<Void, Never>?

    var isFinished: Bool {
        self.lock.withLock { _ in self.resumed }
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        let resultToResume: Result<Void, Error>? = self.lock.withLockUnchecked { _ in
            if let pendingResult = self.pendingResult {
                self.pendingResult = nil
                return pendingResult
            }
            if self.resumed {
                return .failure(CancellationError())
            }
            self.continuation = continuation
            return nil
        }
        if let resultToResume {
            self.resume(continuation, with: resultToResume)
        }
    }

    func setObservation(_ observation: NSKeyValueObservation) {
        let alreadyFinished: Bool = self.lock.withLockUnchecked { _ in
            if self.resumed { return true }
            self.observation = observation
            return false
        }
        if alreadyFinished {
            observation.invalidate()
        }
    }

    func setTimeoutTask(_ task: Task<Void, Never>) {
        let alreadyFinished: Bool = self.lock.withLockUnchecked { _ in
            if self.resumed { return true }
            self.timeoutTask = task
            return false
        }
        if alreadyFinished {
            task.cancel()
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let cleanup: (CheckedContinuation<Void, Error>?, NSKeyValueObservation?, Task<Void, Never>?)? = self.lock.withLockUnchecked { _ in
            guard !self.resumed else { return nil }
            self.resumed = true
            let observationToInvalidate = self.observation
            self.observation = nil
            let taskToCancel = self.timeoutTask
            self.timeoutTask = nil
            let continuationToResume = self.continuation
            if continuationToResume != nil {
                self.continuation = nil
            } else {
                self.pendingResult = result
            }
            return (continuationToResume, observationToInvalidate, taskToCancel)
        }
        guard let (continuationToResume, observationToInvalidate, taskToCancel) = cleanup else { return }
        observationToInvalidate?.invalidate()
        taskToCancel?.cancel()
        if let continuationToResume {
            self.resume(continuationToResume, with: result)
        }
    }

    private func resume(_ continuation: CheckedContinuation<Void, Error>, with result: Result<Void, Error>) {
        switch result {
        case .success:
            continuation.resume()
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }
}
