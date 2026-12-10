import Foundation
import Observation

/// Owns the persisted EQ settings and pushes them into `AudioDSPState`,
/// which the in-process `MTAudioProcessingTap` on the native `AVPlayer`
/// reads on its real-time thread. There is no external audio engine,
/// process tap, or capture permission involved anymore.
@MainActor
@Observable
final class EqualizerService {
    static let shared = EqualizerService()

    enum Status: Equatable {
        case off
        case active
        case standby
        case permissionNeeded
        case error(String)
    }

    private static let settingsKey = "settings.equalizer"

    var settings: EQSettings {
        didSet {
            guard self.settings != oldValue else { return }
            self.defaults.set(try? JSONEncoder().encode(self.settings), forKey: Self.settingsKey)
            AudioDSPState.shared.updateEQ(self.settings)
        }
    }

    /// Bumped by `retryStartIfEnabled()` / `syncForAppExperience()` so views
    /// re-reading `status` (which derives from `PlayerService`) refresh.
    private(set) var statusRevision = 0

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var settings = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(EQSettings.self, from: $0) } ?? .flat
        settings.clampGains()
        self.settings = settings
        AudioDSPState.shared.updateEQ(settings)
    }

    var status: Status {
        _ = self.statusRevision
        guard self.settings.isEnabled else { return .off }
        return PlayerService.shared?.isPlaying == true ? .active : .standby
    }

    func apply(preset: EQPreset) {
        self.update {
            $0.preset = preset
            $0.bandGainsDB = preset.bandGainsDB
        }
    }

    func setGain(forBandAt index: Int, to gainDB: Float) {
        guard self.settings.bandGainsDB.indices.contains(index) else { return }
        self.update {
            $0.bandGainsDB[index] = gainDB
            $0.preset = .custom
        }
    }

    func setPreamp(_ gainDB: Float) {
        self.update { $0.preampDB = gainDB }
    }

    func setEnabled(_ enabled: Bool) {
        self.update { $0.isEnabled = enabled }
    }

    func reset() {
        self.settings = EQSettings(isEnabled: self.settings.isEnabled, preampDB: 0, bandGainsDB: EQPreset.flat.bandGainsDB, preset: .flat)
    }

    func syncForAppExperience() {
        AudioDSPState.shared.updateEQ(self.settings)
        self.statusRevision += 1
    }

    /// Called when playback starts. The tap applies settings live, so this
    /// only re-pushes the current settings and refreshes `status`.
    func retryStartIfEnabled() {
        guard self.settings.isEnabled else { return }
        AudioDSPState.shared.updateEQ(self.settings)
        self.statusRevision += 1
    }

    private func update(_ change: (inout EQSettings) -> Void) {
        var next = self.settings
        change(&next)
        next.clampGains()
        self.settings = next
    }
}
