import AppKit
import SwiftUI

enum PackageResourceLookup {
    static let localizationBundle: Bundle? = {
        let roots = [Bundle.main, Bundle(for: WebKitManager.self)] + Bundle.allBundles + Bundle.allFrameworks
        let directories = roots.flatMap { bundle -> [URL?] in [bundle.resourceURL, bundle.bundleURL, bundle.bundleURL.deletingLastPathComponent(), bundle.executableURL?.deletingLastPathComponent()] }
        return directories.lazy.compactMap { $0.flatMap { Bundle(url: $0.appending(path: "Sangeet_Sangeet.bundle")) } }.first
    }()

    static let brandAccentNSColor = NSColor(named: "AccentColor", bundle: .main)
        ?? localizationBundle.flatMap { NSColor(named: "AccentColor", bundle: $0) }
        ?? NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0.039, green: 0.518, blue: 1.0, alpha: 1.0)
                : NSColor(srgbRed: 0.0, green: 0.478, blue: 1.0, alpha: 1.0)
        }

    static let brandAccent = Color(nsColor: Self.brandAccentNSColor)
}
