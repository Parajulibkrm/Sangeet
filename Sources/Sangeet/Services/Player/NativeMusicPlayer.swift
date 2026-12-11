import AVFoundation
import CoreGraphics
import Foundation
import os

/// Native `AVQueuePlayer`-backed implementation of `MusicWebPlaying`.
///
/// Replaces the WebKit player: streams are resolved by `StreamResolver`,
/// played through an `AVAudioMix` carrying the in-process
/// `MTAudioProcessingTap` equalizer, and state is pushed into
/// `PlayerService.webSync` as `MusicBridgeEvent`s on the native clock.
@MainActor
final class NativeMusicPlayer: NSObject, MusicWebPlaying {
    static let shared = NativeMusicPlayer()

    enum InternalFailure: Error {
        case stalled
        case readyTimeout
    }

    private struct StagedItem {
        let videoId: String
        let item: AVPlayerItem
        let stream: ResolvedStream
    }

    // MARK: - Public surface

    let avPlayer = AVQueuePlayer()

    var isVideoMode = false
    var authBrandIdProvider: (() -> String?)?
    var isAuthenticatedProvider: (() -> Bool)?

    // MARK: - State

    private var currentLoad: MusicWebLoad?
    private var currentStream: ResolvedStream?
    private var lastResolvedStream: ResolvedStream?
    private var stagedNext: StagedItem?
    private var observedCurrentItem: AVPlayerItem?

    private var sponsorBlockSegments: [SponsorBlockSegment] = []
    private var skippedSegmentUUIDs: Set<String> = []
    private var sponsorBlockTask: Task<Void, Never>?

    private var loadTask: Task<Void, Never>?
    private var injectTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?

    private var audioQuality: SettingsManager.PlaybackAudioQuality = .auto
    private var playbackRate: Double = 1.0
    private var crossfadeDuration: Double = 0.0
    private var crossfadeTask: Task<Void, Never>?
    private var volumeLevel: Double = 1
    private var lastPosition: TimeInterval = 0

    private var retriesUsed = 0
    private var triedSecondHost = false
    private var isRecovering = false
    private var isLoadInFlight = false
    private var reportedPlaybackStart = false
    private var lastWatchtimeReportAt: Date?
    private var stallSince: Date?

    private var lyricsRanges: [(startMs: Int, endMs: Int)] = []
    private var lyricsActive = false
    private var lastEmittedLyricsLineIndex: Int?
    private var hasEmittedLyrics = false
    private var lastLyricsEmitAt: ContinuousClock.Instant?
    private var lastPeriodicStateEmit: ContinuousClock.Instant?

    private var periodicObserver: Any?
    private var currentItemObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var notificationTokens: [NSObjectProtocol] = []
    private var observersInstalled = false

    private var isEmittingState = false
    private var pendingStateEmit = false

    override init() {
        super.init()
        self.installPeriodicObserver()
        self.installPlayerObservers()
    }

    // MARK: - MusicWebPlaying

    func load(_ load: MusicWebLoad) {
        self.crossfadeTask?.cancel()
        self.crossfadeTask = nil
        self.installPlayerObservers()
        self.installPeriodicObserver()

        let previousStream = self.currentStream
        let previousPosition = self.lastPosition
        self.currentLoad = load
        self.retriesUsed = 0
        self.triedSecondHost = false
        self.isRecovering = false
        self.lastPosition = load.startAt
        self.stallSince = nil
        self.reportedPlaybackStart = false
        self.lastWatchtimeReportAt = nil
        self.lastPeriodicStateEmit = nil
        self.loadTask?.cancel()
        self.recoveryTask?.cancel()
        self.injectTask?.cancel()
        self.resetSponsorBlockState()

        if let previousStream, previousStream.videoId != load.videoId {
            self.reportWatchtime(videoId: previousStream.videoId, at: previousPosition)
            self.stopReporting(videoId: previousStream.videoId)
        }

        if let staged = self.stagedNext, staged.videoId == load.videoId {
            self.stagedNext = nil
            self.activate(item: staged.item, load: load, stream: staged.stream, resumeAt: load.startAt)
            return
        }
        if let staged = self.stagedNext {
            if staged.item !== self.avPlayer.currentItem {
                self.avPlayer.remove(staged.item)
            }
            self.stagedNext = nil
        }

        let token = load.token
        self.loadTask = Task { [weak self] in
            await self?.performLoad(load: load, resumeAt: load.startAt, useSecondHost: false, token: token)
        }
    }

    func play() {
        self.lastPeriodicStateEmit = nil
        self.applyVolume()
        self.avPlayer.defaultRate = Float(self.playbackRate)
        self.avPlayer.currentItem?.audioTimePitchAlgorithm = .spectral
        self.avPlayer.playImmediately(atRate: Float(self.playbackRate))
        self.reportPlaybackStartIfNeeded()
        self.emitState()
    }

    func pause() {
        self.lastPeriodicStateEmit = nil
        self.crossfadeTask?.cancel()
        self.crossfadeTask = nil
        AudioDSPState.shared.setFadeGain(1.0)
        AudioSpectrumState.shared.reset()
        self.avPlayer.pause()
        self.lastPosition = self.currentSeconds()
        self.reportWatchtimeNow()
        self.emitState()
    }

    func seek(to time: TimeInterval) {
        self.lastPeriodicStateEmit = nil
        let clamped = max(0, time)
        self.lastPosition = clamped
        self.avPlayer.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        if self.lyricsActive {
            self.emitLyrics(force: true)
        }
        self.emitState()
    }

    func setVolume(_ volume: Double) {
        self.volumeLevel = min(max(volume, 0), 1)
        self.avPlayer.volume = Float(self.volumeLevel)
    }

    func injectNext(videoId: String, after sourceVideoId: String) {
        guard let load = self.currentLoad, load.videoId == sourceVideoId, self.avPlayer.currentItem != nil else {
            self.emit(.injection(videoId: videoId, confirmed: false, sourceNotReady: true))
            return
        }
        if self.stagedNext?.videoId == videoId {
            self.emit(.injection(videoId: videoId, confirmed: true, sourceNotReady: false))
            return
        }
        let token = load.token
        self.injectTask?.cancel()
        self.injectTask = Task { [weak self] in
            await self?.performInject(videoId: videoId, sourceVideoId: sourceVideoId, token: token)
        }
    }

    func tearDown() {
        self.crossfadeTask?.cancel()
        self.crossfadeTask = nil
        AudioDSPState.shared.setFadeGain(1.0)
        AudioSpectrumState.shared.reset()
        self.loadTask?.cancel()
        self.injectTask?.cancel()
        self.recoveryTask?.cancel()
        self.resetTask?.cancel()
        self.loadTask = nil
        self.injectTask = nil
        self.recoveryTask = nil
        self.resetTask = nil
        self.resetSponsorBlockState()
        PlayerService.shared?.currentStreamDescription = nil

        if let videoId = self.currentStream?.videoId {
            self.stopReporting(videoId: videoId)
        }

        self.avPlayer.pause()
        self.avPlayer.removeAllItems()
        if let periodicObserver = self.periodicObserver {
            self.avPlayer.removeTimeObserver(periodicObserver)
            self.periodicObserver = nil
        }
        self.currentItemObservation?.invalidate()
        self.currentItemObservation = nil
        self.itemStatusObservation?.invalidate()
        self.itemStatusObservation = nil
        self.externalPlaybackObservation?.invalidate()
        self.externalPlaybackObservation = nil
        for token in self.notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        self.notificationTokens = []
        self.observersInstalled = false

        self.currentLoad = nil
        self.currentStream = nil
        self.lastResolvedStream = nil
        self.stagedNext = nil
        self.observedCurrentItem = nil
        self.lyricsRanges = []
        self.lyricsActive = false
        self.lastEmittedLyricsLineIndex = nil
        self.hasEmittedLyrics = false
        self.lastLyricsEmitAt = nil
        self.lastPeriodicStateEmit = nil
        self.retriesUsed = 0
        self.triedSecondHost = false
        self.isRecovering = false
        self.isLoadInFlight = false
        self.reportedPlaybackStart = false
        self.lastPosition = 0
        self.lastWatchtimeReportAt = nil
        self.stallSince = nil
    }

    func rebuildForAuthDataStoreChange(usesCookieFreeDataStore: Bool) {
        self.resetTask?.cancel()
        self.resetTask = Task {
            await StreamResolver.shared.resetForAccountChange()
        }
        self.injectTask?.cancel()
        self.injectTask = nil
        if let staged = self.stagedNext {
            if staged.item !== self.avPlayer.currentItem {
                self.avPlayer.remove(staged.item)
            }
            self.stagedNext = nil
        }
    }

    func showAirPlayPicker(at screenPoint: CGPoint?) {
        // No-op: AirPlay is handled natively by AVRoutePickerView in SwiftUI.
    }

    // MARK: - Native-only controls

    func setVideoMode(_ enabled: Bool) {
        guard enabled != self.isVideoMode else { return }
        self.isVideoMode = enabled
        guard let load = self.currentLoad, self.currentStream != nil else { return }

        let position = self.currentSeconds()
        self.lastPosition = position
        self.retriesUsed = 0
        self.triedSecondHost = false
        if let staged = self.stagedNext {
            if staged.item !== self.avPlayer.currentItem {
                self.avPlayer.remove(staged.item)
            }
            self.stagedNext = nil
        }
        self.loadTask?.cancel()
        self.recoveryTask?.cancel()
        let token = load.token
        self.loadTask = Task { [weak self] in
            await self?.performLoad(load: load, resumeAt: position, useSecondHost: false, token: token)
        }
    }

    func setPlaybackAudioQuality(_ quality: SettingsManager.PlaybackAudioQuality) {
        self.audioQuality = quality
    }

    func setLoudnessNormalizationEnabled(_ enabled: Bool) {
        AudioDSPState.shared.setLoudnessNormalizationEnabled(enabled)
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = min(max(rate, 0.5), 2.0)
        self.playbackRate = clamped
        self.avPlayer.defaultRate = Float(clamped)
        self.avPlayer.currentItem?.audioTimePitchAlgorithm = .spectral
        if self.avPlayer.rate != 0 {
            self.avPlayer.rate = Float(clamped)
        }
    }

    func setCrossfadeDuration(_ seconds: Double) {
        let clamped = min(max(seconds, 0), 10)
        self.crossfadeDuration = clamped
        if clamped == 0 {
            self.crossfadeTask?.cancel()
            self.crossfadeTask = nil
            AudioDSPState.shared.setFadeGain(1.0)
        }
    }

    /// Ramp fade gain from 0.05 to 1.0 at track start when crossfade is
    /// on; otherwise pin it at 1.0. Cancelled on pause/load/tearDown.
    private func beginCrossfadeIn() {
        self.crossfadeTask?.cancel()
        self.crossfadeTask = nil
        guard self.crossfadeDuration > 0 else {
            AudioDSPState.shared.setFadeGain(1.0)
            return
        }
        AudioDSPState.shared.setFadeGain(0.05)
        let duration = min(self.crossfadeDuration * 0.4, 1.5)
        self.crossfadeTask = Task { [weak self] in
            let steps = max(1, Int(duration * 30))
            for step in 1 ... steps {
                guard self != nil, !Task.isCancelled else { return }
                let progress = Float(step) / Float(steps)
                AudioDSPState.shared.setFadeGain(0.05 + 0.95 * progress)
                try? await Task.sleep(for: .seconds(duration / Double(steps)))
                if Task.isCancelled { return }
            }
            AudioDSPState.shared.setFadeGain(1.0)
        }
    }

    func startLyricsPoll(lineRanges: [(startMs: Int, endMs: Int)]) {
        self.lyricsRanges = lineRanges
        self.lyricsActive = true
        self.installPeriodicObserver()
        self.emitLyrics(force: true)
    }

    func startLyricsPoll(lineRanges: [[String: Int]]) {
        let converted: [(startMs: Int, endMs: Int)] = lineRanges.compactMap { entry in
            guard let start = entry["startMs"] else { return nil }
            return (startMs: start, endMs: entry["endMs"] ?? Int.max)
        }
        self.startLyricsPoll(lineRanges: converted)
    }

    func stopLyricsPoll() {
        self.lyricsRanges = []
        self.lyricsActive = false
        self.lastEmittedLyricsLineIndex = nil
        self.hasEmittedLyrics = false
        self.lastLyricsEmitAt = nil
        self.installPeriodicObserver()
        self.emit(.lyrics(lineIndex: nil, timeMs: nil))
    }

    // MARK: - Loading

    private func performLoad(load: MusicWebLoad, resumeAt: TimeInterval, useSecondHost: Bool, token: String) async {
        self.isLoadInFlight = true
        defer { self.isLoadInFlight = false }
        do {
            let stream: ResolvedStream
            let url: URL
            if useSecondHost, let previous = self.lastResolvedStream,
               let swapped = StreamResolver.secondHostURL(for: self.playableURL(for: previous))
            {
                stream = previous
                url = swapped
            } else if !self.isVideoMode, let localStream = await self.localStreamIfAvailable(videoId: load.videoId) {
                stream = localStream
                url = self.playableURL(for: stream)
            } else {
                stream = try await self.resolveStream(videoId: load.videoId)
                self.lastResolvedStream = stream
                url = self.playableURL(for: stream)
            }
            guard !Task.isCancelled, self.currentLoad?.token == token else { return }

            let asset = self.makeAsset(url: url, stream: stream)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 15
            if let mix = await AudioProcessingTapFactory.makeAudioMix(for: asset, loudnessDB: stream.loudnessDB) {
                item.audioMix = mix
            }
            guard !Task.isCancelled, self.currentLoad?.token == token else { return }

            // An AVPlayerItem only progresses to .readyToPlay once it is in a
            // player, so install it now and wait there. State emitted meanwhile
            // reports hasReadyMedia=false, which MusicWebSync ignores until ready.
            self.avPlayer.removeAllItems()
            self.avPlayer.insert(item, after: nil)
            if let staged = self.stagedNext, staged.item !== item {
                self.avPlayer.insert(staged.item, after: item)
            }
            self.observedCurrentItem = item
            self.currentStream = stream
            self.lastResolvedStream = stream
            AudioDSPState.shared.setLoudnessDB(stream.loudnessDB)

            try await self.waitUntilReady(item)
            guard !Task.isCancelled, self.currentLoad?.token == token else { return }

            self.applyPlaybackEndTime(to: item, stream: stream)
            self.activate(item: item, load: load, stream: stream, resumeAt: resumeAt)
        } catch {
            guard !Task.isCancelled, self.currentLoad?.token == token else { return }
            self.isRecovering = false
            self.scheduleRecovery(error: error)
        }
    }

    private func activate(item: AVPlayerItem, load: MusicWebLoad, stream: ResolvedStream, resumeAt: TimeInterval) {
        self.lastPeriodicStateEmit = nil
        item.preferredForwardBufferDuration = 15
        self.installItemStatusObservation(item)
        if self.avPlayer.currentItem !== item {
            self.avPlayer.removeAllItems()
            self.avPlayer.insert(item, after: nil)
        }
        if let staged = self.stagedNext, staged.item !== item {
            self.avPlayer.insert(staged.item, after: item)
        }
        self.observedCurrentItem = item
        self.currentStream = stream
        self.lastResolvedStream = stream
        AudioDSPState.shared.setLoudnessDB(stream.loudnessDB)
        self.resetSponsorBlockState()
        PlayerService.shared?.currentStreamDescription = stream.qualityDescription
        self.scheduleBackgroundCachingIfNeeded(for: stream)
        self.startSponsorBlockFetch(for: stream, token: load.token)
        self.retriesUsed = 0
        self.triedSecondHost = false
        self.isRecovering = false
        self.reportedPlaybackStart = false
        self.stallSince = nil

        if resumeAt > 0.5 {
            self.lastPosition = resumeAt
            self.avPlayer.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
        }
        item.audioTimePitchAlgorithm = .spectral
        self.avPlayer.defaultRate = Float(self.playbackRate)
        if load.wantsPlayback {
            self.applyVolume()
            self.beginCrossfadeIn()
            self.avPlayer.playImmediately(atRate: Float(self.playbackRate))
        } else {
            self.crossfadeTask?.cancel()
            self.crossfadeTask = nil
            AudioDSPState.shared.setFadeGain(1.0)
            self.avPlayer.pause()
        }
        if load.wantsPlayback {
            self.reportPlaybackStartIfNeeded()
        }
        self.emitState()
    }

    private func resetSponsorBlockState() {
        self.sponsorBlockTask?.cancel()
        self.sponsorBlockTask = nil
        self.sponsorBlockSegments = []
        self.skippedSegmentUUIDs = []
    }

    private func startSponsorBlockFetch(for stream: ResolvedStream, token: String?) {
        self.sponsorBlockTask?.cancel()
        self.sponsorBlockTask = nil
        guard SettingsManager.shared.sponsorBlockEnabled else { return }
        let videoId = stream.videoId
        let categories = SettingsManager.shared.sponsorBlockCategories
        self.sponsorBlockTask = Task { [weak self] in
            let segments = await SponsorBlockService.shared.segments(for: videoId, categories: categories)
            guard let self, !Task.isCancelled,
                  self.currentLoad?.token == token,
                  self.currentStream?.videoId == videoId
            else { return }
            self.sponsorBlockSegments = segments
        }
    }

    private func performInject(videoId: String, sourceVideoId: String, token: String) async {
        do {
            let stream: ResolvedStream
            if !self.isVideoMode, let localStream = await self.localStreamIfAvailable(videoId: videoId) {
                stream = localStream
            } else {
                stream = try await self.resolveStream(videoId: videoId)
            }
            guard !Task.isCancelled, self.currentLoad?.token == token,
                  self.currentLoad?.videoId == sourceVideoId, self.avPlayer.currentItem != nil
            else { return }

            let asset = self.makeAsset(url: self.playableURL(for: stream), stream: stream)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 5
            if let mix = await AudioProcessingTapFactory.makeAudioMix(for: asset, loudnessDB: stream.loudnessDB) {
                item.audioMix = mix
            }
            guard !Task.isCancelled, self.currentLoad?.token == token,
                  self.currentLoad?.videoId == sourceVideoId, let currentItem = self.avPlayer.currentItem
            else { return }

            if let old = self.stagedNext, old.item !== currentItem {
                self.avPlayer.remove(old.item)
            }
            self.stagedNext = StagedItem(videoId: videoId, item: item, stream: stream)
            self.applyPlaybackEndTime(to: item, stream: stream)
            self.avPlayer.insert(item, after: currentItem)
            self.emit(.injection(videoId: videoId, confirmed: true, sourceNotReady: false))
        } catch {
            guard !Task.isCancelled, self.currentLoad?.token == token else { return }
            DiagnosticsLogger.player.warning("NativeMusicPlayer: injectNext resolve failed for \(videoId): \(String(describing: error))")
            self.emit(.injection(videoId: videoId, confirmed: false, sourceNotReady: true))
        }
    }

    private func waitUntilReady(_ item: AVPlayerItem) async throws {
        let box = MusicPlayerItemReadyBox()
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

    // MARK: - Recovery

    private func scheduleRecovery(error: Error) {
        guard !self.isRecovering, let load = self.currentLoad else { return }
        guard self.retriesUsed < 2 else {
            self.isRecovering = false
            DiagnosticsLogger.player.error("NativeMusicPlayer: playback failed after retries for \(load.videoId): \(String(describing: error))")
            PlayerService.shared?.webSync.navigationFailed()
            return
        }
        self.retriesUsed += 1
        self.isRecovering = true
        let position = self.currentSeconds() > 0 ? self.currentSeconds() : self.lastPosition
        if position > 0 {
            self.lastPosition = position
        }
        let is403 = self.isLikelyHTTP403(error)
        var useSecondHost = false
        if !is403, !self.triedSecondHost, let previous = self.lastResolvedStream,
           StreamResolver.secondHostURL(for: self.playableURL(for: previous)) != nil
        {
            useSecondHost = true
            self.triedSecondHost = true
        }
        let source = self.lastResolvedStream?.source
        let videoId = load.videoId
        let token = load.token
        let resumeAt = self.lastPosition

        self.recoveryTask?.cancel()
        self.recoveryTask = Task { [weak self] in
            guard let self else { return }
            if is403 {
                if source == .visionOS || source == .visionOSHLS {
                    await StreamResolver.shared.markVisionOSFileStreamRefused()
                } else if let source {
                    await StreamResolver.shared.markSourceRefused(videoId: videoId, source: source)
                }
            }
            await self.performLoad(load: load, resumeAt: resumeAt, useSecondHost: useSecondHost, token: token)
        }
    }

    private func isLikelyHTTP403(_ error: Error) -> Bool {
        let nsError = error as NSError
        if "\(nsError.localizedDescription) \(nsError.userInfo)".contains("403") {
            return true
        }
        return nsError.domain == NSURLErrorDomain && nsError.code == -1011
    }

    // MARK: - Stream helpers

    private func playableURL(for stream: ResolvedStream) -> URL {
        if self.isVideoMode, let videoURL = stream.videoURL {
            return videoURL
        }
        return stream.audioURL
    }

    private func makeAsset(url: URL, stream: ResolvedStream) -> AVURLAsset {
        if url.isFileURL {
            return AVURLAsset(url: url)
        }
        var headers = stream.headers
        if headers["User-Agent"] == nil, headers["user-agent"] == nil, !stream.userAgent.isEmpty {
            headers["User-Agent"] = stream.userAgent
        }
        // AVURLAssetHTTPHeaderFieldsKey has no Swift declaration in this SDK;
        // its value is the literal string below (verified against the symbol).
        let options: [String: Any] = headers.isEmpty ? [:] : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        return AVURLAsset(url: url, options: options)
    }

    /// Instant zero-network playback: an offline download wins, then the LRU
    /// cache. The synthetic stream's `qualityDescription` reads e.g.
    /// "Offline · AAC 256 kbps" / "Cached · AAC 128 kbps" (or just
    /// "Offline" / "Cached" with no codec), which `activate` publishes.
    private func localStreamIfAvailable(videoId: String) async -> ResolvedStream? {
        guard !self.isVideoMode else { return nil }
        if let downloaded = TrackDownloadManager.shared.downloadedTrack(for: videoId),
           let fileURL = TrackDownloadManager.shared.localFileURL(for: videoId)
        {
            let codecLabel = downloaded.codecLabel.map { "Offline · \($0)" } ?? "Offline"
            return ResolvedStream(
                videoId: videoId,
                audioURL: fileURL,
                videoURL: nil,
                isHLS: false,
                userAgent: "",
                headers: [:],
                durationSeconds: downloaded.song.duration,
                loudnessDB: downloaded.loudnessDB,
                source: .visionOS,
                tracking: nil,
                hasVideo: false,
                title: downloaded.song.title,
                artist: downloaded.song.artistsDisplay,
                thumbnailURL: downloaded.song.thumbnailURL,
                bitrateKbps: downloaded.bitrateKbps,
                codecLabel: codecLabel
            )
        }
        if let cached = await LocalTrackCache.shared.cachedTrack(for: videoId) {
            let codecLabel = cached.codecLabel.map { "Cached · \($0)" } ?? "Cached"
            let fallbackDuration = cached.durationSeconds
                ?? self.knownQueueDuration(for: videoId)
            return ResolvedStream(
                videoId: videoId,
                audioURL: cached.fileURL,
                videoURL: nil,
                isHLS: false,
                userAgent: "",
                headers: [:],
                durationSeconds: fallbackDuration,
                loudnessDB: cached.loudnessDB,
                source: .visionOS,
                tracking: nil,
                hasVideo: false,
                title: nil,
                artist: nil,
                thumbnailURL: nil,
                bitrateKbps: cached.bitrateKbps,
                codecLabel: codecLabel
            )
        }
        return nil
    }

    /// Once a network stream is active, quietly cache it for instant replay.
    private func scheduleBackgroundCachingIfNeeded(for stream: ResolvedStream) {
        guard !stream.isHLS, !self.isVideoMode, !stream.audioURL.isFileURL,
              SettingsManager.shared.trackCacheLimitMB > 0
        else { return }
        Task.detached(priority: .utility) {
            await LocalTrackCache.shared.cacheInBackground(stream: stream)
        }
    }

    private func resolveStream(videoId: String) async throws -> ResolvedStream {
        let preferHighQuality = self.audioQuality == .high || self.audioQuality == .auto
        return try await StreamResolver.shared.resolveAudio(
            videoId: videoId,
            preferHighQuality: preferHighQuality,
            preferVideo: self.isVideoMode,
            authProvider: self.makeAuthProvider()
        )
    }

    private func makeAuthProvider() -> @Sendable () async -> StreamAuthContext? {
        let brandId = self.authBrandIdProvider?()
        let isAuthenticated = self.isAuthenticatedProvider?() ?? true
        return {
            guard isAuthenticated else { return nil }
            let material = await NativeCookieStore.shared.authMaterial(for: "youtube.com")
            guard let cookieHeader = material.cookieHeader, !cookieHeader.isEmpty,
                  let sapisid = material.sapisid, !sapisid.isEmpty
            else { return nil }
            return StreamAuthContext(cookieHeader: cookieHeader, sapisid: sapisid, brandId: brandId)
        }
    }

    // MARK: - Reporting

    private func reportPlaybackStartIfNeeded() {
        guard !self.reportedPlaybackStart, let stream = self.currentStream,
              self.currentLoad?.wantsPlayback == true
        else { return }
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
        self.reportWatchtime(videoId: stream.videoId, at: self.currentSeconds())
    }

    private func reportWatchtime(videoId: String, at position: TimeInterval) {
        let duration = self.durationSeconds()
        let isPlaying = self.avPlayer.rate != 0
        let provider = self.makeAuthProvider()
        Task {
            await PlaybackReporter.shared.reportWatchtime(
                videoId: videoId,
                currentTime: position,
                duration: duration,
                isPlaying: isPlaying,
                authProvider: provider
            )
        }
    }

    private func reportWatchtimePeriodic() {
        let now = Date()
        if let last = self.lastWatchtimeReportAt, now.timeIntervalSince(last) < 10 {
            return
        }
        self.lastWatchtimeReportAt = now
        self.reportWatchtimeNow()
    }

    private func stopReporting(videoId: String) {
        Task {
            await PlaybackReporter.shared.stopReporting(videoId: videoId)
        }
    }

    // MARK: - State emission

    private func emit(_ event: MusicBridgeEvent) {
        PlayerService.shared?.webSync.handle(event)
    }

    private func emitState() {
        guard !self.isEmittingState else {
            self.pendingStateEmit = true
            return
        }
        self.isEmittingState = true
        defer { self.isEmittingState = false }
        repeat {
            self.pendingStateEmit = false
            self.deliverState()
        } while self.pendingStateEmit
    }

    private func deliverState() {
        guard let load = self.currentLoad else { return }
        let stream = self.currentStream
        let videoId = stream?.videoId ?? load.videoId
        let hasReadyMedia = self.avPlayer.currentItem?.status == .readyToPlay
        let state = MusicWebState(
            token: load.token,
            videoId: videoId,
            isPlaying: self.isPlaying,
            progress: self.currentSeconds(),
            duration: self.durationSeconds(),
            isAd: false,
            hasReadyMedia: hasReadyMedia,
            title: stream?.title ?? "",
            artist: stream?.artist ?? "",
            thumbnailURL: stream?.thumbnailURL,
            likeStatus: nil,
            hasVideo: stream?.hasVideo ?? false
        )
        self.emit(.state(state))
    }

    private func emitLyrics(force: Bool = false) {
        guard self.lyricsActive else { return }
        let timeMs = Int((self.currentSeconds() * 1000).rounded())
        let lineIndex = self.currentLyricsLineIndex(atMs: timeMs)
        let now = ContinuousClock.now
        let lineChanged = !self.hasEmittedLyrics || lineIndex != self.lastEmittedLyricsLineIndex
        let elapsedEnough = self.lastLyricsEmitAt.map { now - $0 >= .milliseconds(250) } ?? true
        guard force || lineChanged || elapsedEnough else { return }
        self.hasEmittedLyrics = true
        self.lastEmittedLyricsLineIndex = lineIndex
        self.lastLyricsEmitAt = now
        self.emit(.lyrics(lineIndex: lineIndex, timeMs: timeMs))
    }

    /// Binary search over `lyricsRanges` (sorted by `startMs`) for the line
    /// containing `timeMs`, or `nil` when the position is before the first
    /// line or in a gap between lines.
    private func currentLyricsLineIndex(atMs timeMs: Int) -> Int? {
        let ranges = self.lyricsRanges
        guard !ranges.isEmpty else { return nil }
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].startMs <= timeMs {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let candidate = low - 1
        guard candidate >= 0 else { return nil }
        let range = ranges[candidate]
        guard timeMs >= range.startMs, timeMs < range.endMs else { return nil }
        return candidate
    }

    private var isPlaying: Bool {
        self.avPlayer.rate != 0 || self.avPlayer.timeControlStatus == .playing
    }

    private func currentSeconds() -> TimeInterval {
        let seconds = CMTimeGetSeconds(self.avPlayer.currentTime())
        return seconds.isFinite ? max(0, seconds) : 0
    }

    private func knownQueueDuration(for videoId: String) -> TimeInterval? {
        if let track = PlayerService.shared?.currentTrack, track.videoId == videoId, let duration = track.duration, duration > 0 {
            return duration
        }
        if let queued = PlayerService.shared?.queue.first(where: { $0.videoId == videoId }), let duration = queued.duration, duration > 0 {
            return duration
        }
        return nil
    }

    private func resolvedDuration(for stream: ResolvedStream) -> TimeInterval? {
        if let duration = stream.durationSeconds, duration > 0 {
            return duration
        }
        return self.knownQueueDuration(for: stream.videoId)
    }

    /// YouTube's `ftypdash` AAC-LC containers frequently report 2× the true audio
    /// duration in `AVPlayerItem.duration`, causing `AVQueuePlayer` to flush audio
    /// at the real end while its clock keeps ticking through silence forever.
    /// Setting `forwardPlaybackEndTime` clamps the item's end cleanly to its real
    /// duration so `AVQueuePlayer` fires `didPlayToEndTime` and advances gaplessly.
    private func applyPlaybackEndTime(to item: AVPlayerItem, stream: ResolvedStream) {
        guard !stream.isHLS, let realDuration = self.resolvedDuration(for: stream), realDuration > 0 else { return }
        let rawDuration = CMTimeGetSeconds(item.duration)
        if !rawDuration.isFinite || rawDuration <= 0 || rawDuration > realDuration + 0.5 {
            item.forwardPlaybackEndTime = CMTime(seconds: realDuration + 0.2, preferredTimescale: 600)
        }
    }

    private func durationSeconds() -> TimeInterval {
        if let stream = self.currentStream, let duration = self.resolvedDuration(for: stream) {
            return duration
        }
        if let item = self.avPlayer.currentItem {
            let duration = CMTimeGetSeconds(item.duration)
            if duration.isFinite, duration > 0 {
                return duration
            }
        }
        return 0
    }

    private func applyVolume() {
        self.avPlayer.volume = Float(min(max(self.volumeLevel, 0), 1))
    }

    // MARK: - Observers

    private func installPeriodicObserver() {
        if let periodicObserver = self.periodicObserver {
            self.avPlayer.removeTimeObserver(periodicObserver)
            self.periodicObserver = nil
        }
        let intervalMs: CMTimeValue = self.lyricsActive ? 100 : 500
        self.periodicObserver = self.avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(value: intervalMs, timescale: 1000),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePeriodicTick()
            }
        }
    }

    private nonisolated static func observeCurrentItem(
        of player: AVQueuePlayer,
        handler: @escaping @Sendable () -> Void
    ) -> NSKeyValueObservation {
        player.observe(\.currentItem, options: [.new]) { _, _ in
            handler()
        }
    }

    private nonisolated static func observeExternalPlayback(
        of player: AVQueuePlayer,
        handler: @escaping @Sendable (Bool) -> Void
    ) -> NSKeyValueObservation {
        player.observe(\.isExternalPlaybackActive, options: [.new]) { observedPlayer, _ in
            handler(observedPlayer.isExternalPlaybackActive)
        }
    }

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

    private func installPlayerObservers() {
        guard !self.observersInstalled else { return }
        self.observersInstalled = true

        self.currentItemObservation = Self.observeCurrentItem(of: self.avPlayer) { [weak self] in
            Task { @MainActor in
                self?.handleCurrentItemChange()
            }
        }
        self.externalPlaybackObservation = Self.observeExternalPlayback(of: self.avPlayer) { [weak self] connected in
            Task { @MainActor in
                self?.emit(.airPlay(isConnected: connected))
            }
        }

        let notifications: [(Notification.Name, String)] = [
            (AVPlayerItem.didPlayToEndTimeNotification, "ended"),
            (AVPlayerItem.failedToPlayToEndTimeNotification, "failed"),
            (AVPlayerItem.playbackStalledNotification, "stalled"),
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

    private func installItemStatusObservation(_ item: AVPlayerItem) {
        self.itemStatusObservation?.invalidate()
        self.itemStatusObservation = Self.observeItemStatus(of: item) { [weak self, weak item] in
            Task { @MainActor in
                guard let item else { return }
                self?.handleItemStatus(item)
            }
        }
    }

    private func handlePeriodicTick() {
        guard self.currentLoad != nil else { return }

        if let staged = self.stagedNext, staged.item === self.avPlayer.currentItem {
            self.handleCurrentItemChange()
            return
        }

        let position = self.currentSeconds()
        if position > 0 {
            self.lastPosition = position
        }

        if self.crossfadeDuration > 0, self.avPlayer.rate > 0,
           let stream = self.currentStream,
           let realDuration = self.resolvedDuration(for: stream),
           realDuration > self.crossfadeDuration + 4
        {
            let remaining = realDuration - position
            if remaining > 0 && remaining <= self.crossfadeDuration {
                AudioDSPState.shared.setFadeGain(Float(max(0.05, remaining / self.crossfadeDuration)))
            }
        }

        // Guard against ftypdash / AudioQueue end-of-stream where AVQueuePlayer's
        // clock reaches or passes the track's true duration without firing `ended`.
        if !self.isLoadInFlight, !self.isRecovering, self.avPlayer.rate > 0,
           let load = self.currentLoad, let stream = self.currentStream,
           let realDuration = self.resolvedDuration(for: stream), realDuration > 5,
           position >= realDuration - 0.15
        {
            if let staged = self.stagedNext {
                if staged.item !== self.avPlayer.currentItem {
                    self.avPlayer.advanceToNextItem()
                }
                self.handleCurrentItemChange()
            } else if self.observedCurrentItem != nil {
                self.avPlayer.pause()
                self.observedCurrentItem = nil
                self.lastPosition = realDuration
                self.reportWatchtimeNow()
                self.stopReporting(videoId: stream.videoId)
                self.emit(.ended(token: load.token, videoId: stream.videoId))
            }
            return
        }

        if SettingsManager.shared.sponsorBlockEnabled, self.avPlayer.rate > 0, !self.sponsorBlockSegments.isEmpty,
           let segment = self.sponsorBlockSegments.first(where: { !self.skippedSegmentUUIDs.contains($0.uuid) && $0.contains(position) })
        {
            self.skippedSegmentUUIDs.insert(segment.uuid)
            DiagnosticsLogger.player.warning("NativeMusicPlayer: SponsorBlock skipped \(segment.category.rawValue) (\(segment.startTime)s -> \(segment.endTime)s)")
            self.seek(to: segment.endTime)
            return
        }

        if !self.isLoadInFlight, !self.isRecovering,
           self.avPlayer.currentItem?.status == .readyToPlay,
           self.avPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate,
           self.avPlayer.rate != 0
        {
            if let stallSince = self.stallSince {
                if Date().timeIntervalSince(stallSince) > 8 {
                    self.stallSince = nil
                    DiagnosticsLogger.player.warning("NativeMusicPlayer: playback stalled for \(Int(Date().timeIntervalSince(stallSince)))s, recovering")
                    self.scheduleRecovery(error: InternalFailure.stalled)
                    return
                }
            } else {
                self.stallSince = Date()
            }
        } else if self.avPlayer.timeControlStatus != .waitingToPlayAtSpecifiedRate {
            self.stallSince = nil
        }

        if self.lyricsActive {
            self.emitLyrics()
        }
        self.reportWatchtimePeriodic()
        if self.lyricsActive {
            let now = ContinuousClock.now
            if let last = self.lastPeriodicStateEmit, now - last < .milliseconds(250) {
                // Throttled: at most one state emit per 250ms while lyrics
                // are active, instead of a 10 Hz UI redraw storm.
            } else {
                self.lastPeriodicStateEmit = now
                self.emitState()
            }
        } else {
            self.emitState()
        }
    }

    private func handleCurrentItemChange() {
        guard let item = self.avPlayer.currentItem else { return }
        item.preferredForwardBufferDuration = 15
        item.audioTimePitchAlgorithm = .spectral
        self.avPlayer.defaultRate = Float(self.playbackRate)
        if item === self.observedCurrentItem, self.stagedNext?.item !== item {
            return
        }
        self.installItemStatusObservation(item)

        guard let staged = self.stagedNext, staged.item === item else {
            self.observedCurrentItem = item
            return
        }

        if let previous = self.currentStream {
            self.reportWatchtime(videoId: previous.videoId, at: self.lastPosition)
            self.stopReporting(videoId: previous.videoId)
        }
        let preservedToken = self.currentLoad?.token ?? UUID().uuidString
        let wantsPlayback = self.currentLoad?.wantsPlayback ?? true
        self.stagedNext = nil
        self.observedCurrentItem = item
        self.currentLoad = MusicWebLoad(
            videoId: staged.videoId,
            startAt: 0,
            wantsPlayback: wantsPlayback,
            token: preservedToken
        )
        self.currentStream = staged.stream
        self.lastResolvedStream = staged.stream
        self.applyPlaybackEndTime(to: item, stream: staged.stream)
        AudioDSPState.shared.setLoudnessDB(staged.stream.loudnessDB)
        self.resetSponsorBlockState()
        PlayerService.shared?.currentStreamDescription = staged.stream.qualityDescription
        self.scheduleBackgroundCachingIfNeeded(for: staged.stream)
        self.startSponsorBlockFetch(for: staged.stream, token: preservedToken)
        self.retriesUsed = 0
        self.triedSecondHost = false
        self.reportedPlaybackStart = false
        self.lastWatchtimeReportAt = nil
        self.lastPosition = 0
        self.stallSince = nil
        if wantsPlayback {
            self.applyVolume()
            self.beginCrossfadeIn()
            self.avPlayer.playImmediately(atRate: Float(self.playbackRate))
        }
        self.reportPlaybackStartIfNeeded()
        self.emitState()
    }

    private func handleItemStatus(_ item: AVPlayerItem) {
        guard item === self.avPlayer.currentItem, item.status == .failed else { return }
        let position = self.currentSeconds()
        if position > 0 {
            self.lastPosition = position
        }

        // Guard against ftypdash / AudioQueue end-of-stream where AVQueuePlayer's
        // clock reaches or passes the track's true duration without firing `ended`.
        if !self.isLoadInFlight, !self.isRecovering, self.avPlayer.rate > 0,
           let load = self.currentLoad, let stream = self.currentStream,
           let realDuration = self.resolvedDuration(for: stream), realDuration > 5,
           position >= realDuration - 0.15
        {
            if let staged = self.stagedNext {
                if staged.item !== self.avPlayer.currentItem {
                    self.avPlayer.advanceToNextItem()
                }
                self.handleCurrentItemChange()
            } else if self.observedCurrentItem != nil {
                self.avPlayer.pause()
                self.observedCurrentItem = nil
                self.lastPosition = realDuration
                self.reportWatchtimeNow()
                self.stopReporting(videoId: stream.videoId)
                self.emit(.ended(token: load.token, videoId: stream.videoId))
            }
            return
        }
        if let error = item.error {
            DiagnosticsLogger.player.warning("NativeMusicPlayer: item failed: \(String(describing: error))")
            self.scheduleRecovery(error: error)
        }
    }

    private func handleItemNotification(kind: String, item: AVPlayerItem?, error: Error?) {
        switch kind {
        case "ended":
            guard let item, item === self.observedCurrentItem,
                  let load = self.currentLoad, let stream = self.currentStream
            else { return }
            // AVQueuePlayer advances `currentItem` (to the next queued item or nil)
            // before our async main-actor handler runs, so NEVER require
            // `item === self.avPlayer.currentItem` here.
            if let staged = self.stagedNext, staged.item === self.avPlayer.currentItem {
                self.handleCurrentItemChange()
                return
            }
            self.observedCurrentItem = nil
            self.stagedNext = nil
            self.lastPosition = self.durationSeconds()
            self.reportWatchtimeNow()
            self.stopReporting(videoId: stream.videoId)
            self.emit(.ended(token: load.token, videoId: stream.videoId))
        case "failed":
            guard let item, item === self.avPlayer.currentItem else { return }
            let failure = error ?? item.error ?? InternalFailure.readyTimeout
            DiagnosticsLogger.player.warning("NativeMusicPlayer: item failed to play to end: \(String(describing: failure))")
            self.scheduleRecovery(error: failure)
        case "stalled":
            guard let item, item === self.avPlayer.currentItem else { return }
            if self.stallSince == nil {
                self.stallSince = Date()
            }
            DiagnosticsLogger.player.warning("NativeMusicPlayer: playback stalled notification")
        default:
            break
        }
    }
}

/// Exactly-once resumption state for `NativeMusicPlayer.waitUntilReady`.
/// The KVO callback, the 20-second timeout task, and task cancellation can
/// all race to finish the wait; the lock guarantees the checked continuation
/// is resumed exactly once, and that the KVO token and timeout task are
/// cleaned up immediately (including when cleanup wins the race against
/// registration, in which case registration performs the cleanup itself).
private final class MusicPlayerItemReadyBox: @unchecked Sendable {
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
