import Foundation
import Observation

@MainActor
@Observable
final class UpdaterService {
    var automaticChecksEnabled: Bool = false

    var canCheckForUpdates: Bool {
        false
    }

    var lastUpdateCheckDate: Date? {
        nil
    }

    func checkForUpdates() {}
}
