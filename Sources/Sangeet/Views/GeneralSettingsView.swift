import SwiftUI

struct GeneralSettingsView: View {
    @Environment(AuthService.self) private var authService
    @Environment(TrackDownloadManager.self) private var downloadManager
    @State private var settings = SettingsManager.shared
    @State private var cacheSize = String(localized: "Calculating...")
    @State private var localTrackCacheSize = String(localized: "Calculating...")
    @State private var isClearing = false
    @State private var signOutFailurePresented = false
    @State private var updateService = UpdateCheckService.shared

    var updaterService: UpdaterService

    var body: some View {
        Form {
            self.accountSection
            Section(String(localized: "Appearance")) {
                Self.picker(String(localized: "App Appearance"), self.$settings.appearance, AppAppearance.allCases, \.displayName)
                    .help(String(localized: "Choose light or dark mode for Sangeet, or match the macOS setting"))
            }
            self.behaviorSection
            Section(String(localized: "Language")) {
                Self.picker(String(localized: "Content Language"), self.$settings.contentLanguage, SettingsManager.ContentLanguage.allCases, \.displayName)
                    .help(String(localized: "Choose the language for content and search results from YouTube Music"))
            }
            Section(String(localized: "Storage")) {
                Self.row(String(localized: "Image Cache"), self.cacheSize) {
                    Button(self.isClearing ? String(localized: "Clearing...") : String(localized: "Clear Cache")) {
                        Task { await self.clearCache() }
                    }
                    .disabled(self.isClearing)
                }
                Self.row(String(localized: "Local Track Cache"), self.localTrackCacheSize) {
                    Button(String(localized: "Clear")) {
                        Task { await self.clearLocalTrackCache() }
                    }
                }
                Picker(String(localized: "Local Track Cache Limit"), selection: self.$settings.trackCacheLimitMB) {
                    Text(String(localized: "Off")).tag(0)
                    Text(String(localized: "250 MB")).tag(250)
                    Text(String(localized: "500 MB")).tag(500)
                    Text(String(localized: "1 GB")).tag(1024)
                    Text(String(localized: "2 GB")).tag(2048)
                }
                .onChange(of: self.settings.trackCacheLimitMB) { _, newValue in
                    Task { await LocalTrackCache.shared.setMaxDiskBytes(Int64(newValue) * 1024 * 1024) }
                }
                Self.row(String(localized: "Offline Downloads"), self.offlineDownloadsDetail) {
                    Button(String(localized: "Remove All"), role: .destructive) {
                        self.downloadManager.clearAllDownloads()
                    }
                    .disabled(self.downloadManager.tracks.isEmpty)
                }
            }
            #if DEBUG
                Section(String(localized: "Debug")) {
                    Toggle(String(localized: "Use Legacy macOS 15 UI"), isOn: self.$settings.useLegacyMacOS15UI)
                        .help(String(localized: "Force macOS 15 fallback views and materials while running on macOS 26+ for compatibility debugging"))
                    Text(String(localized: "Disables Liquid Glass, the Command Bar, and Apple Intelligence UI surfaces until toggled off."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            #endif
            self.aboutSection
        }
        .formStyle(.grouped)
        .alert(String(localized: "Sign Out Incomplete"), isPresented: self.$signOutFailurePresented) {
            Button(String(localized: "Retry")) { self.signOut() }
            Button(String(localized: "OK"), role: .cancel) { self.signOutFailurePresented = false }
        } message: {
            Text("Sangeet could not remove saved sign-in data. Try signing out again before quitting.", comment: "Sign-out durable storage failure message")
        }
        .frame(minWidth: 400, minHeight: 300)
        .localizedNavigationTitle("General")
        .task {
            await self.updateCacheSize()
            await self.updateLocalTrackCacheSize()
        }
    }

    private var accountSection: some View {
        Section(String(localized: "Account")) {
            let isLoggedIn = self.authService.state.isLoggedIn
            Self.row(String(localized: "Account"), isLoggedIn ? String(localized: "Signed in to YouTube") : String(localized: "Not signed in"), headline: true) {
                if isLoggedIn {
                    Button(String(localized: "Sign Out")) { self.signOut() }
                }
            }
        }
    }

    private var behaviorSection: some View {
        Section(String(localized: "Behavior")) {
            Self.picker(String(localized: "App Mode"), self.$settings.appExperience, AppExperience.allCases, \.displayName)
                .help(String(localized: "Choose whether to show YouTube Music, YouTube, or both"))
            Toggle("Haptic Feedback", isOn: self.$settings.hapticFeedbackEnabled)
                .help(String(localized: "Provide tactile feedback for actions on Force Touch trackpads"))
            Toggle(String(localized: "Swipe to Go Back"), isOn: self.$settings.swipeToGoBackEnabled)
                .help(String(localized: "Swipe right on the trackpad to return to the previous page, using the Swipe between pages gesture from System Settings"))
            Self.picker(String(localized: "Default Page on Launch"), self.$settings.defaultLaunchPage, SettingsManager.LaunchPage.allCases, \.displayName)
        }
    }

    private var updatesSection: some View {
        Section(String(localized: "Updates")) {
            @Bindable var updater = self.updaterService
            Toggle("Automatically check for updates", isOn: $updater.automaticChecksEnabled)
            let lastCheck = self.updaterService.lastUpdateCheckDate.map { String(localized: "Last checked: \($0, format: .relative(presentation: .named))") }
            Self.row(String(localized: "Software Update"), lastCheck ?? String(localized: "Never checked")) {
                Button(String(localized: "Check Now")) { self.updaterService.checkForUpdates() }
                    .disabled(!self.updaterService.canCheckForUpdates)
            }
        }
    }

    private var aboutSection: some View {
        Section(String(localized: "About")) {
            LabeledContent(String(localized: "Version"), value: Self.appVersion)
            Self.row(String(localized: "Check for Updates"), self.updateStatusDetail) {
                self.updateStatusControl
            }
            Text(String(localized: "Native macOS YouTube Music player (UI derived from Kaset, stream engine inspired by ytm-rs)"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var updateStatusDetail: String {
        switch self.updateService.status {
        case .idle:
            return ""
        case .checking:
            return String(localized: "Checking…")
        case .upToDate:
            return String(localized: "Up to date")
        case .updateAvailable(let info):
            return String(localized: "Update available: v\(info.version)")
        case .error(let message):
            return message
        }
    }

    @ViewBuilder private var updateStatusControl: some View {
        switch self.updateService.status {
        case .checking:
            ProgressView()
                .controlSize(.small)
        case .updateAvailable(let info):
            Button(String(localized: "Download")) {
                self.updateService.openDownload(for: info)
            }
        case .upToDate:
            Button(String(localized: "Check Again")) {
                Task { await self.updateService.checkForUpdates() }
            }
        case .idle, .error:
            Button(String(localized: "Check for Updates")) {
                Task { await self.updateService.checkForUpdates() }
            }
        }
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }

    private static func picker<Value: Hashable & Identifiable>(
        _ title: String,
        _ selection: Binding<Value>,
        _ values: [Value],
        _ name: KeyPath<Value, String>
    ) -> some View {
        Picker(title, selection: selection) {
            ForEach(values) { Text($0[keyPath: name]).tag($0) }
        }
    }

    private static func row(_ title: String, _ detail: String, headline: Bool = false, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(headline ? .headline : .body)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            trailing()
        }
        .padding(.vertical, 4)
    }

    private func signOut() {
        Task { self.signOutFailurePresented = await self.authService.signOut() == false }
    }

    private func updateCacheSize() async {
        self.cacheSize = await ByteCountFormatter.string(fromByteCount: ImageCache.shared.diskCacheSize(), countStyle: .file)
    }

    private var offlineDownloadsDetail: String {
        let count = self.downloadManager.tracks.count
        let size = ByteCountFormatter.string(fromByteCount: self.downloadManager.totalDiskBytes, countStyle: .file)
        let countText = count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
        return "\(countText) · \(size)"
    }

    private func updateLocalTrackCacheSize() async {
        let bytes = await LocalTrackCache.shared.diskUsageBytes()
        let count = await LocalTrackCache.shared.cachedCount()
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let countText = count == 1 ? String(localized: "1 track") : String(localized: "\(count) tracks")
        self.localTrackCacheSize = "\(size) · \(countText)"
    }

    private func clearLocalTrackCache() async {
        await LocalTrackCache.shared.clearAll()
        await self.updateLocalTrackCacheSize()
    }

    private func clearCache() async {
        self.isClearing = true
        await ImageCache.shared.clearAllCaches()
        await self.updateCacheSize()
        self.isClearing = false
    }
}
