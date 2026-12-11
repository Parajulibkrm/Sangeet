import AppKit
import Foundation
import Observation

struct AppReleaseInfo: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let notes: String
    let releasePageURL: URL
    let dmgDownloadURL: URL?
}

@MainActor
@Observable
final class UpdateCheckService {
    static let shared = UpdateCheckService()
    static let defaultRepository = "Parajulibkrm/Sangeet"

    enum Status: Equatable {
        case idle
        case checking
        case upToDate(currentVersion: String)
        case updateAvailable(AppReleaseInfo)
        case error(String)
    }

    private(set) var status: Status = .idle

    @ObservationIgnored private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    var repository: String {
        if let value = Bundle.main.object(forInfoDictionaryKey: "SangeetGitHubRepository") as? String {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let value = UserDefaults.standard.string(forKey: "sangeetGitHubRepository") {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return Self.defaultRepository
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.0"
    }

    /// GitHub answers 403/429 when the 60-requests-per-hour anonymous limit for this
    /// network is used up; say when it resets instead of showing a bare status code.
    nonisolated static func failureMessage(for response: HTTPURLResponse) -> String {
        let status = response.statusCode
        let remaining = response.value(forHTTPHeaderField: "x-ratelimit-remaining")
        guard status == 429 || (status == 403 && remaining == "0") else {
            return "Could not check for updates (HTTP \(status))."
        }
        guard let reset = response.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init) else {
            return "GitHub's update-check limit was reached. Try again in an hour."
        }
        let time = Date(timeIntervalSince1970: reset).formatted(date: .omitted, time: .shortened)
        return "GitHub's update-check limit was reached. Try again after \(time)."
    }

    func checkForUpdates(presentAlertIfInteractive: Bool = false) async {
        guard !UITestConfig.isRunningUnitTests else { return }
        guard self.status != .checking else { return }

        self.status = .checking
        self.status = await self.resolveStatus()

        if presentAlertIfInteractive {
            self.presentAlert(for: self.status)
        }
    }

    private func resolveStatus() async -> Status {
        let apiResult = await self.fetchFromAPI()
        let info: AppReleaseInfo
        switch apiResult {
        case let .success(release):
            info = release
        case let .failure(apiError):
            // The anonymous API allows 60 requests/hour per IP, which a shared
            // (CGNAT) address exhausts. The web redirect has no such limit.
            guard let release = await self.fetchFromWebRedirect() else { return .error(apiError.message) }
            info = release
        }
        return Self.isVersion(info.version, newerThan: self.currentVersion)
            ? .updateAvailable(info)
            : .upToDate(currentVersion: self.currentVersion)
    }

    private struct CheckFailure: Error {
        let message: String
    }

    private func fetchFromAPI() async -> Result<AppReleaseInfo, CheckFailure> {
        guard let url = URL(string: "https://api.github.com/repos/\(self.repository)/releases/latest") else {
            return .failure(CheckFailure(message: "Could not check for updates."))
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Sangeet-macOS", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await self.session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == 404 {
                    return .failure(CheckFailure(message: "No published releases found yet."))
                }
                guard (200...299).contains(httpResponse.statusCode) else {
                    return .failure(CheckFailure(message: Self.failureMessage(for: httpResponse)))
                }
            }
            guard let info = Self.parseRelease(data) else {
                return .failure(CheckFailure(message: "Could not read the latest release information."))
            }
            return .success(info)
        } catch {
            return .failure(CheckFailure(message: "Could not check for updates. \(error.localizedDescription)"))
        }
    }

    private func fetchFromWebRedirect() async -> AppReleaseInfo? {
        guard let url = URL(string: "https://github.com/\(self.repository)/releases/latest") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.setValue("Sangeet-macOS", forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await self.session.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let finalURL = httpResponse.url
        else { return nil }
        return Self.releaseFromTagPageURL(finalURL, repository: self.repository)
    }

    /// Builds release info from `https://github.com/<repo>/releases/tag/<tag>`, the
    /// page `/releases/latest` redirects to. The DMG URL follows the release naming.
    nonisolated static func releaseFromTagPageURL(_ url: URL, repository: String) -> AppReleaseInfo? {
        let parts = url.pathComponents
        guard parts.count >= 2, parts[parts.count - 2] == "tag" else { return nil }
        let tagName = parts[parts.count - 1]
        let version = strippedVersion(tagName)
        guard !version.isEmpty, version.first?.isNumber == true else { return nil }
        return AppReleaseInfo(
            version: version,
            tagName: tagName,
            title: tagName,
            notes: "",
            releasePageURL: url,
            dmgDownloadURL: URL(string: "https://github.com/\(repository)/releases/download/\(tagName)/Sangeet-\(version).dmg")
        )
    }

    func openDownload(for release: AppReleaseInfo) {
        NSWorkspace.shared.open(release.dmgDownloadURL ?? release.releasePageURL)
    }

    // MARK: - Alert

    private func presentAlert(for status: Status) {
        let alert = NSAlert()
        alert.alertStyle = .informational

        switch status {
        case .idle, .checking:
            return
        case .updateAvailable(let info):
            alert.messageText = String(localized: "Sangeet \(info.version) is Available")
            alert.informativeText = Self.truncatedNotes(info.notes)
            alert.addButton(withTitle: String(localized: "Download Update"))
            alert.addButton(withTitle: String(localized: "View Release Notes"))
            alert.addButton(withTitle: String(localized: "Later"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                self.openDownload(for: info)
            case .alertSecondButtonReturn:
                NSWorkspace.shared.open(info.releasePageURL)
            default:
                break
            }
        case .upToDate(let currentVersion):
            alert.messageText = String(localized: "You're Up to Date")
            alert.informativeText = String(localized: "Sangeet \(currentVersion) is currently the newest version available.")
            alert.addButton(withTitle: String(localized: "OK"))
            _ = alert.runModal()
        case .error(let message):
            alert.messageText = String(localized: "Couldn't Check for Updates")
            alert.informativeText = message
            alert.addButton(withTitle: String(localized: "OK"))
            _ = alert.runModal()
        }
    }

    private static func truncatedNotes(_ notes: String) -> String {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return String(localized: "A new version of Sangeet is available.")
        }
        let limit = 600
        if trimmed.count <= limit {
            return trimmed
        }
        return String(trimmed.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    // MARK: - Parsing & comparison (nonisolated, testable)

    nonisolated static func parseRelease(_ data: Data) -> AppReleaseInfo? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        let tagName = payload.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tagName.isEmpty, let releasePageURL = URL(string: payload.htmlURL) else {
            return nil
        }
        let version = strippedVersion(tagName)
        let rawTitle = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = rawTitle.isEmpty ? tagName : rawTitle
        let dmgDownloadURL = payload.assets?.first { asset in
            let name = asset.name?.lowercased() ?? ""
            let download = asset.browserDownloadURL?.lowercased() ?? ""
            return name.hasSuffix(".dmg") || download.hasSuffix(".dmg")
        }.flatMap { asset in
            asset.browserDownloadURL.flatMap(URL.init(string:))
        }
        return AppReleaseInfo(
            version: version,
            tagName: tagName,
            title: title,
            notes: payload.body ?? "",
            releasePageURL: releasePageURL,
            dmgDownloadURL: dmgDownloadURL
        )
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let candidateComponents = versionComponents(candidate)
        let currentComponents = versionComponents(current)
        let count = max(candidateComponents.count, currentComponents.count, 3)
        for index in 0..<count {
            let candidateValue = index < candidateComponents.count ? candidateComponents[index] : 0
            let currentValue = index < currentComponents.count ? currentComponents[index] : 0
            if candidateValue != currentValue {
                return candidateValue > currentValue
            }
        }
        return false
    }

    nonisolated private static func strippedVersion(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("v") || result.hasPrefix("V") {
            result.removeFirst()
        }
        return result
    }

    nonisolated private static func versionComponents(_ value: String) -> [Int] {
        let stripped = strippedVersion(value)
        let core = stripped.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? stripped
        return core.split(separator: ".").map { part in
            var digits = ""
            for character in part {
                if character.isNumber {
                    digits.append(character)
                } else {
                    break
                }
            }
            return Int(digits) ?? 0
        }
    }

    private struct Payload: Decodable, Sendable {
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let assets: [Asset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case assets
        }

        struct Asset: Decodable, Sendable {
            let name: String?
            let browserDownloadURL: String?

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }
    }
}
