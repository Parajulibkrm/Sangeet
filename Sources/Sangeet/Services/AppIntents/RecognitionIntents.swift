import AppIntents
import AppKit
import Foundation

struct IdentifySongIntent: AppIntent {
    static let title: LocalizedStringResource = "Identify Song"
    static let description = IntentDescription("Listen in the background and identify a song playing nearby with Sangeet.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        NSWorkspace.shared.open(URL(string: "sangeet://identify")!)
        return .result(dialog: "Listening for music in Sangeet…")
    }
}

struct IdentifyAndPlaySongIntent: AppIntent {
    static let title: LocalizedStringResource = "Identify & Play Song"
    static let description = IntentDescription("Identify a song playing nearby and automatically play it in Sangeet.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        NSWorkspace.shared.open(URL(string: "sangeet://identify?autoplay=1")!)
        return .result(dialog: "Listening and will auto-play in Sangeet…")
    }
}

struct IdentifyMacAudioIntent: AppIntent {
    static let title: LocalizedStringResource = "Identify Mac Audio"
    static let description = IntentDescription("Identify music currently playing on your Mac (works with headphones) and play it in Sangeet.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        NSWorkspace.shared.open(URL(string: "sangeet://identify?source=mac&autoplay=1")!)
        return .result(dialog: "Listening to Mac audio in Sangeet…")
    }
}
