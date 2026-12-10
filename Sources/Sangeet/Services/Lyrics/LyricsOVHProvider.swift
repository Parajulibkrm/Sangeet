import Foundation

/// Lightweight plain-lyrics fallback provider using the public `api.lyrics.ovh`
/// endpoint when neither LRCLIB nor YouTube Music has lyrics for a track.
struct LyricsOVHProvider: LyricsProvider {
    let name = "lyrics.ovh"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()

    func search(info: LyricsSearchInfo) async -> LyricResult {
        let artist = Self.primaryArtist(from: info.artist)
        let title = info.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty,
              let encodedArtist = artist.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let encodedTitle = title.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.lyrics.ovh/v1/\(encodedArtist)/\(encodedTitle)")
        else { return .unavailable }

        do {
            let (data, response) = try await Self.session.data(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return .unavailable
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = json["lyrics"] as? String
            else { return .unavailable }
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return .unavailable }
            return .plain(Lyrics(text: cleaned, source: "lyrics.ovh"))
        } catch {
            return .unavailable
        }
    }

    private static func primaryArtist(from artist: String) -> String {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = trimmed.components(separatedBy: ",").first {
            return first.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}
