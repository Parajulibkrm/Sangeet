import Foundation
import Observation

@MainActor
@Observable
final class SongRecognitionHistory {
    struct Entry: Identifiable, Codable, Equatable, Sendable {
        let id: UUID
        let title: String
        let artist: String
        let videoId: String?
        let thumbnailURL: URL?
        let recognizedAt: Date
    }

    static let shared = SongRecognitionHistory()

    private(set) var entries: [Entry] = []

    @ObservationIgnored private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = applicationSupport
                .appendingPathComponent("Sangeet", isDirectory: true)
                .appendingPathComponent("recognized-songs.json")
        }
        self.load()
    }

    func record(title: String, artist: String, song: Song?, at date: Date = Date()) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }

        var preservedVideoId: String?
        var preservedThumbnailURL: URL?
        if let existingIndex = self.entries.firstIndex(where: { existing in
            existing.title.lowercased() == trimmedTitle.lowercased()
                && existing.artist.lowercased() == trimmedArtist.lowercased()
                && abs(date.timeIntervalSince(existing.recognizedAt)) < 300
        }) {
            let existing = self.entries.remove(at: existingIndex)
            preservedVideoId = existing.videoId
            preservedThumbnailURL = existing.thumbnailURL
        }

        let entry = Entry(
            id: UUID(),
            title: trimmedTitle,
            artist: trimmedArtist,
            videoId: song?.videoId ?? preservedVideoId,
            thumbnailURL: song?.thumbnailURL ?? preservedThumbnailURL,
            recognizedAt: date
        )
        self.entries.insert(entry, at: 0)
        if self.entries.count > 200 {
            self.entries.removeLast(self.entries.count - 200)
        }
        self.save()
    }

    func remove(id: UUID) {
        self.entries.removeAll { $0.id == id }
        self.save()
    }

    func clearAll() {
        self.entries.removeAll()
        self.save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: self.fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let loaded = try? decoder.decode([Entry].self, from: data) {
            self.entries = loaded
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self.entries) else { return }
        let directory = self.fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: self.fileURL, options: [.atomic])
    }
}
