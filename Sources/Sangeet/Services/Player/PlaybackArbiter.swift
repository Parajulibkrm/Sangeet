import Foundation
import Observation

@MainActor
@Observable
final class PlaybackArbiter {
    private(set) var activeSource: AppSource = .music

    private let playerService: PlayerService

    init(playerService: PlayerService) {
        self.playerService = playerService
    }

    func musicDidStartPlaying() {
        self.activeSource = .music
    }

    var routesMediaKeysToVideo: Bool {
        false
    }
}
