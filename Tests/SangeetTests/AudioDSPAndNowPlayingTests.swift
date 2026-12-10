import AppKit
import Foundation
import MediaPlayer
import Testing

@testable import Sangeet

// Serialized: EqualizerService and the NowPlaying tests mutate the shared
// `AudioDSPState.shared` singleton, so they must not run concurrently.
@Suite(.serialized)
@MainActor
struct AudioDSPAndNowPlayingTests {
    // MARK: - Helpers

    private func resetSharedDSP() {
        AudioDSPState.shared.updateEQ(.flat)
        AudioDSPState.shared.setLoudnessNormalizationEnabled(false)
        AudioDSPState.shared.setLoudnessDB(nil)
    }

    private func approx(_ value: Float, _ expected: Float, tolerance: Float = 0.01) -> Bool {
        abs(value - expected) < tolerance
    }

    private func makeSnapshot(enabled: Bool, loudnessDB: Float?) -> AudioDSPState.Snapshot {
        AudioDSPState.Snapshot(eq: .flat, loudnessNormalizationEnabled: enabled, loudnessDB: loudnessDB)
    }

    // MARK: - Loudness normalization gain math

    @Test
    func loudnessGainIsUnityWhenDisabled() {
        let snapshot = makeSnapshot(enabled: false, loudnessDB: -10)
        #expect(snapshot.loudnessGain(effectiveDB: -10) == 1)
        #expect(snapshot.loudnessGain(effectiveDB: 10) == 1)
        #expect(snapshot.loudnessGain(effectiveDB: nil) == 1)
    }

    @Test
    func loudnessGainIsUnityWithoutLoudnessData() {
        let snapshot = makeSnapshot(enabled: true, loudnessDB: nil)
        #expect(snapshot.loudnessGain(effectiveDB: nil) == 1)
    }

    @Test
    func loudnessGainCompensatesTowardTarget() {
        let snapshot = makeSnapshot(enabled: true, loudnessDB: 0)
        // Quieter than target (negative dB) → boost; louder (positive) → cut.
        #expect(approx(snapshot.loudnessGain(effectiveDB: 0), 1))
        #expect(approx(snapshot.loudnessGain(effectiveDB: -6.0206), 2, tolerance: 0.02))
        #expect(approx(snapshot.loudnessGain(effectiveDB: 6.0206), 0.5, tolerance: 0.01))
        #expect(approx(snapshot.loudnessGain(effectiveDB: -3), 1.4125, tolerance: 0.01))
        #expect(approx(snapshot.loudnessGain(effectiveDB: 3), 0.7079, tolerance: 0.01))
    }

    @Test
    func loudnessGainClampsToBounds() {
        let snapshot = makeSnapshot(enabled: true, loudnessDB: 0)
        // Very quiet track: raw gain 10^(20/20) = 10, clamped to the 2.0 ceiling.
        #expect(snapshot.loudnessGain(effectiveDB: -20) == 2.0)
        #expect(snapshot.loudnessGain(effectiveDB: -100) == 2.0)
        // Very loud track: raw gain 0.1, clamped to the 0.25 floor.
        #expect(snapshot.loudnessGain(effectiveDB: 20) == 0.25)
        #expect(snapshot.loudnessGain(effectiveDB: 100) == 0.25)
    }

    @Test
    func passthroughSnapshotNeverGains() {
        #expect(AudioDSPState.Snapshot.passthrough.loudnessGain(effectiveDB: -12) == 1)
        #expect(AudioDSPState.Snapshot.passthrough.loudnessGain(effectiveDB: 12) == 1)
    }

    @Test
    func sharedDSPStateRoundTripsUpdates() {
        defer { resetSharedDSP() }

        AudioDSPState.shared.updateEQ(EQSettings(
            isEnabled: true, preampDB: 2,
            bandGainsDB: EQPreset.rock.bandGainsDB, preset: .rock
        ))
        AudioDSPState.shared.setLoudnessNormalizationEnabled(true)
        AudioDSPState.shared.setLoudnessDB(-4)

        let snapshot = AudioDSPState.shared.snapshot()
        #expect(snapshot != nil)
        #expect(snapshot?.eq.preset == .rock)
        #expect(snapshot?.eq.bandGainsDB == EQPreset.rock.bandGainsDB)
        #expect(snapshot?.loudnessNormalizationEnabled == true)
        #expect(snapshot?.loudnessDB == -4)
        // 10^(4/20) ≈ 1.585, inside the clamp bounds.
        #expect(approx(snapshot?.loudnessGain(effectiveDB: snapshot?.loudnessDB) ?? 0, 1.5849, tolerance: 0.01))

        AudioDSPState.shared.setLoudnessDB(nil)
        #expect(AudioDSPState.shared.snapshot()?.loudnessDB == nil)
    }

    // MARK: - EqualizerService

    private func makeEqualizerService() -> (EqualizerService, UserDefaults, String) {
        let suiteName = "SongeetTests.EQ.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (EqualizerService(defaults: defaults), defaults, suiteName)
    }

    @Test
    func equalizerStartsFlatAndOff() {
        defer { resetSharedDSP() }
        let (service, _, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        #expect(service.settings == .flat)
        #expect(service.settings.isEnabled == false)
        #expect(service.status == .off)
        #expect(AudioDSPState.shared.snapshot()?.eq == .flat)
    }

    @Test
    func equalizerApplyingPresetUpdatesSettingsAndSharedDSP() {
        defer { resetSharedDSP() }
        let (service, _, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        service.apply(preset: .bassBooster)
        #expect(service.settings.preset == .bassBooster)
        #expect(service.settings.bandGainsDB == EQPreset.bassBooster.bandGainsDB)

        let snapshot = AudioDSPState.shared.snapshot()
        #expect(snapshot?.eq.preset == .bassBooster)
        #expect(snapshot?.eq.bandGainsDB == EQPreset.bassBooster.bandGainsDB)
    }

    @Test
    func equalizerClampsBandAndPreampGains() {
        defer { resetSharedDSP() }
        let (service, _, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        service.setGain(forBandAt: 0, to: 100)
        #expect(service.settings.bandGainsDB[0] == EQSettings.maxGainDB)
        #expect(service.settings.preset == .custom)

        service.setGain(forBandAt: 1, to: -100)
        #expect(service.settings.bandGainsDB[1] == EQSettings.minGainDB)

        service.setPreamp(100)
        #expect(service.settings.preampDB == EQSettings.maxGainDB)
        service.setPreamp(-100)
        #expect(service.settings.preampDB == EQSettings.minGainDB)

        // Out-of-range band indices are ignored, not clamped into existence.
        let before = service.settings
        service.setGain(forBandAt: 99, to: 5)
        service.setGain(forBandAt: -1, to: 5)
        #expect(service.settings == before)

        #expect(AudioDSPState.shared.snapshot()?.eq == service.settings)
    }

    @Test
    func equalizerEnableDisableNeverRequiresPermission() {
        defer { resetSharedDSP() }
        let (service, _, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        #expect(service.status != .permissionNeeded)
        #expect(service.status == .off)

        service.setEnabled(true)
        #expect(service.settings.isEnabled)
        // The native tap needs no capture permission: active or standby only.
        #expect(service.status == .active || service.status == .standby)
        #expect(service.status != .permissionNeeded)
        #expect(service.status != .off)
        if case .error = service.status {
            Issue.record("Equalizer status should not be an error after enabling")
        }
        #expect(AudioDSPState.shared.snapshot()?.eq.isEnabled == true)

        service.retryStartIfEnabled()
        #expect(service.status != .permissionNeeded)
        service.syncForAppExperience()
        #expect(service.status != .permissionNeeded)

        service.setEnabled(false)
        #expect(service.status == .off)
        #expect(service.status != .permissionNeeded)
        #expect(AudioDSPState.shared.snapshot()?.eq.isEnabled == false)
    }

    @Test
    func equalizerResetFlattensButKeepsEnabledState() {
        defer { resetSharedDSP() }
        let (service, _, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        service.apply(preset: .rock)
        service.setPreamp(6)
        service.setEnabled(true)
        service.reset()

        #expect(service.settings.bandGainsDB == EQPreset.flat.bandGainsDB)
        #expect(service.settings.preampDB == 0)
        #expect(service.settings.preset == .flat)
        #expect(service.settings.isEnabled == true)
        #expect(AudioDSPState.shared.snapshot()?.eq.bandGainsDB == EQPreset.flat.bandGainsDB)
    }

    @Test
    func equalizerPersistsAcrossInstances() {
        defer { resetSharedDSP() }
        let (service, defaults, suiteName) = makeEqualizerService()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        service.apply(preset: .jazz)
        service.setGain(forBandAt: 2, to: 90) // clamps to +12 on the way in
        service.setEnabled(true)

        let restored = EqualizerService(defaults: defaults)
        #expect(restored.settings.preset == .custom)
        #expect(restored.settings.bandGainsDB[2] == EQSettings.maxGainDB)
        #expect(restored.settings.isEnabled == true)
        #expect(restored.settings == service.settings)
    }

    // MARK: - NowPlayingManager desiredClaim

    @Test
    func desiredClaimMapsPlaybackStates() {
        typealias Claim = NowPlayingManager.NowPlayingClaim
        #expect(NowPlayingManager.desiredClaim(state: .playing, hasTrack: true) == .stateOnly(.playing))
        #expect(NowPlayingManager.desiredClaim(state: .playing, hasTrack: false) == .stateOnly(.playing))
        #expect(NowPlayingManager.desiredClaim(state: .buffering, hasTrack: true) == .handsOff)
        #expect(NowPlayingManager.desiredClaim(state: .loading, hasTrack: true) == .handsOff)
        #expect(NowPlayingManager.desiredClaim(state: .buffering, hasTrack: false) == .handsOff)
        #expect(NowPlayingManager.desiredClaim(state: .loading, hasTrack: false) == .handsOff)
        #expect(NowPlayingManager.desiredClaim(state: .paused, hasTrack: true) == .stateOnly(.paused))
        #expect(NowPlayingManager.desiredClaim(state: .idle, hasTrack: true) == .stateOnly(.paused))
        #expect(NowPlayingManager.desiredClaim(state: .ended, hasTrack: true) == .stateOnly(.paused))
        #expect(NowPlayingManager.desiredClaim(state: .error("boom"), hasTrack: true) == .stateOnly(.paused))
        #expect(NowPlayingManager.desiredClaim(state: .paused, hasTrack: false) == .release)
        #expect(NowPlayingManager.desiredClaim(state: .idle, hasTrack: false) == .release)
        #expect(NowPlayingManager.desiredClaim(state: .ended, hasTrack: false) == .release)
        #expect(NowPlayingManager.desiredClaim(state: .error("boom"), hasTrack: false) == Claim.release)
    }

    // MARK: - NowPlayingManager apply

    @Test
    func applyHandsOffAndReleaseWithoutOwnershipAreNoOps() {
        let mock = MockNowPlayingInfoPublishing()
        #expect(NowPlayingManager.apply(.handsOff, to: mock, ownership: .none) == .none)
        #expect(NowPlayingManager.apply(.release, to: mock, ownership: .none) == .none)
        #expect(mock.calls.isEmpty)
        #expect(mock.playbackState == .stopped)
    }

    @Test
    func applyHandsOffKeepsExistingOwnershipAndPlays() {
        let stateOnly = MockNowPlayingInfoPublishing()
        #expect(NowPlayingManager.apply(.handsOff, to: stateOnly, ownership: .stateOnly) == .stateOnly)
        #expect(stateOnly.playbackState == .playing)
        #expect(stateOnly.calls.isEmpty)

        let claim = MockNowPlayingInfoPublishing(hasNativeClaim: true)
        #expect(NowPlayingManager.apply(.handsOff, to: claim, ownership: .claim) == .claim)
        #expect(claim.playbackState == .playing)
        #expect(claim.calls.isEmpty)

        // Ownership claimed but the native claim is gone: hands off entirely.
        let gone = MockNowPlayingInfoPublishing(hasNativeClaim: false)
        #expect(NowPlayingManager.apply(.handsOff, to: gone, ownership: .claim) == .none)
        #expect(gone.playbackState == .stopped)
        #expect(gone.calls.isEmpty)
    }

    @Test
    func applyStateOnlyClearsNativeClaimThenSetsState() {
        let mock = MockNowPlayingInfoPublishing(hasNativeClaim: true)
        let ownership = NowPlayingManager.apply(.stateOnly(.paused), to: mock, ownership: .claim)
        #expect(ownership == .stateOnly)
        #expect(mock.calls == [.clearNowPlayingInfo])
        #expect(mock.hasNativeClaim == false)
        #expect(mock.playbackState == .paused)

        let noClaim = MockNowPlayingInfoPublishing(hasNativeClaim: false)
        #expect(NowPlayingManager.apply(.stateOnly(.playing), to: noClaim, ownership: .none) == .stateOnly)
        #expect(noClaim.calls.isEmpty)
        #expect(noClaim.playbackState == .playing)
    }

    @Test
    func applyReleaseStopsAndClearsWhenClaimed() {
        let claim = MockNowPlayingInfoPublishing(hasNativeClaim: true)
        claim.playbackState = .playing
        #expect(NowPlayingManager.apply(.release, to: claim, ownership: .claim) == .none)
        #expect(claim.playbackState == .stopped)
        #expect(claim.calls == [.clearNowPlayingInfo])

        let stateOnly = MockNowPlayingInfoPublishing()
        stateOnly.playbackState = .paused
        #expect(NowPlayingManager.apply(.release, to: stateOnly, ownership: .stateOnly) == .none)
        #expect(stateOnly.playbackState == .stopped)
        #expect(stateOnly.calls.isEmpty)

        // Claimed ownership but no native claim present: release is a no-op.
        let gone = MockNowPlayingInfoPublishing(hasNativeClaim: false)
        gone.playbackState = .playing
        #expect(NowPlayingManager.apply(.release, to: gone, ownership: .claim) == .none)
        #expect(gone.playbackState == .playing)
        #expect(gone.calls.isEmpty)
    }

    @Test
    func applyClaimPublishesMetadataAndSetsState() {
        let mock = MockNowPlayingInfoPublishing()
        let ownership = NowPlayingManager.apply(
            .claim(title: "Never Gonna Give You Up", artist: "Rick Astley", playbackState: .playing),
            to: mock, ownership: .none
        )
        #expect(ownership == .claim)
        #expect(mock.calls == [.publishNativeClaim(title: "Never Gonna Give You Up", artist: "Rick Astley")])
        #expect(mock.hasNativeClaim == true)
        #expect(mock.playbackState == .playing)

        let paused = MockNowPlayingInfoPublishing()
        _ = NowPlayingManager.apply(
            .claim(title: "Song", artist: "", playbackState: .paused),
            to: paused, ownership: .stateOnly
        )
        #expect(paused.playbackState == .paused)
        #expect(paused.calls == [.publishNativeClaim(title: "Song", artist: "")])
    }

    @Test
    func applyOwnershipSequenceClaimToStateOnlyToRelease() {
        let mock = MockNowPlayingInfoPublishing()
        var ownership: NowPlayingManager.NativeNowPlayingOwnership = .none

        ownership = NowPlayingManager.apply(
            .claim(title: "Song", artist: "Artist", playbackState: .playing),
            to: mock, ownership: ownership
        )
        #expect(ownership == .claim)
        #expect(mock.playbackState == .playing)

        ownership = NowPlayingManager.apply(.stateOnly(.paused), to: mock, ownership: ownership)
        #expect(ownership == .stateOnly)
        #expect(mock.hasNativeClaim == false)
        #expect(mock.playbackState == .paused)

        ownership = NowPlayingManager.apply(.release, to: mock, ownership: ownership)
        #expect(ownership == .none)
        #expect(mock.playbackState == .stopped)
        #expect(mock.calls == [
            .publishNativeClaim(title: "Song", artist: "Artist"),
            .clearNowPlayingInfo,
        ])
    }

    @Test
    func nativeClaimPlaybackStateMapsToMediaPlayerState() {
        #expect(NowPlayingManager.NativeClaimPlaybackState.playing.mediaPlayerPlaybackState == .playing)
        #expect(NowPlayingManager.NativeClaimPlaybackState.paused.mediaPlayerPlaybackState == .paused)
    }

    @Test
    func publishFullMetadataArtworkCallbackSafeOffMainQueue() async {
        let image = NSImage(size: NSSize(width: 64, height: 64))
        let center = MPNowPlayingInfoCenter.default()
        defer { center.clearNowPlayingInfo() }

        center.publishFullMetadata(NativeNowPlayingMetadata(
            title: "Test Track",
            artist: "Test Artist",
            album: "Test Album",
            duration: 180,
            elapsedTime: 12,
            isPlaying: true,
            artwork: image
        ))

        let artwork = center.nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        #expect(artwork != nil)

        let returnedSize: CGSize? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let rendered = artwork?.image(at: CGSize(width: 64, height: 64))
                continuation.resume(returning: rendered?.size)
            }
        }
        #expect(returnedSize == CGSize(width: 64, height: 64))
    }
}

// MARK: - Mock NowPlayingInfoPublishing

@MainActor
private final class MockNowPlayingInfoPublishing: NowPlayingInfoPublishing {
    enum Call: Equatable {
        case publishNativeClaim(title: String, artist: String)
        case publishFullMetadata(title: String, artist: String, isPlaying: Bool)
        case clearNowPlayingInfo
    }

    var playbackState: MPNowPlayingPlaybackState = .stopped
    private(set) var hasNativeClaim: Bool
    private(set) var calls: [Call] = []

    init(hasNativeClaim: Bool = false) {
        self.hasNativeClaim = hasNativeClaim
    }

    func publishNativeClaim(title: String, artist: String) {
        calls.append(.publishNativeClaim(title: title, artist: artist))
        hasNativeClaim = true
    }

    func publishFullMetadata(_ metadata: NativeNowPlayingMetadata) {
        calls.append(.publishFullMetadata(
            title: metadata.title, artist: metadata.artist, isPlaying: metadata.isPlaying
        ))
        hasNativeClaim = true
        playbackState = metadata.isPlaying ? .playing : .paused
    }

    func clearNowPlayingInfo() {
        calls.append(.clearNowPlayingInfo)
        hasNativeClaim = false
    }
}
