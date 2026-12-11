import Foundation

enum CookieRestoreResult: Equatable, Sendable {
    case ready
    case unavailable
    case failed
}

@MainActor
@Observable
final class NativeCookieStore: WebKitManagerProtocol {
    struct AuthMaterial: Equatable, Sendable {
        let cookieHeader: String?
        let sapisid: String?
        let totalCookieCount: Int
        let domainCookieCount: Int
    }

    enum State {
        case restoring(Task<CookieRestoreResult, Never>)
        case settled(CookieRestoreResult)
        case login(baseline: [HTTPCookie])
        case clearing(Task<Bool, Never>)
    }

    static let backupDelay: Duration = .seconds(5)
    static let rotationInterval: TimeInterval = 60

    static let shared = NativeCookieStore(
        credentialStore: UITestConfig.isRunningUnitTests ? .inMemory() : .live,
        startsRestore: !UITestConfig.isRunningUnitTests
    )
    static let origin = "https://music.youtube.com"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    private(set) var cookiesDidChange: Date = .distantPast

    @ObservationIgnored private var state: State = .settled(.ready)
    @ObservationIgnored private var cookies: [HTTPCookie] = []
    @ObservationIgnored private var stagedCookies: [HTTPCookie]?
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored private var rotationTask: Task<Bool, Never>?
    @ObservationIgnored private var lastRotationAttempt: Date = .distantPast
    @ObservationIgnored let archive: CookieArchive
    private let logger = DiagnosticsLogger.webKit

    init(credentialStore: CredentialStore = .live, startsRestore: Bool = true) {
        self.archive = CookieArchive(store: credentialStore)
        if startsRestore {
            self.startRestore()
        }
    }

    static func makeTestInstance(credentialStore: CredentialStore = .inMemory()) -> NativeCookieStore {
        NativeCookieStore(credentialStore: credentialStore, startsRestore: false)
    }

    func getSAPISID() async -> String? {
        self.pruneExpiredCookies()
        return AuthCookies.sapisid(in: self.cookies)
    }

    func allCookies() async -> [HTTPCookie] {
        self.pruneExpiredCookies()
        return self.cookies
    }

    func authMaterial(for domain: String) async -> AuthMaterial {
        self.pruneExpiredCookies()
        return Self.authMaterial(from: self.cookies, domain: domain)
    }

    nonisolated static func authMaterial(from cookies: [HTTPCookie], domain: String, now: Date = Date()) -> AuthMaterial {
        let valid = cookies.filter { !AuthCookies.isExpired($0, now: now) }
        let domainCookies = AuthCookies.cookies(valid, matching: domain)
        return AuthMaterial(
            cookieHeader: domainCookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: domainCookies)["Cookie"],
            sapisid: AuthCookies.sapisid(in: domainCookies, now: now),
            totalCookieCount: valid.count,
            domainCookieCount: domainCookies.count
        )
    }

    func authHeader(for origin: String = NativeCookieStore.origin) -> String? {
        self.pruneExpiredCookies()
        return Self.authHeader(from: self.cookies, origin: origin)
    }

    nonisolated static func authHeader(from cookies: [HTTPCookie], origin: String, now: Date = Date()) -> String? {
        let schemes: [(header: String, cookie: String)] = [
            ("SAPISIDHASH", "SAPISID"),
            ("SAPISID1PHASH", "__Secure-1PAPISID"),
            ("SAPISID3PHASH", "__Secure-3PAPISID"),
        ]
        let timestamp = Int(now.timeIntervalSince1970)
        let parts = schemes.compactMap { scheme -> String? in
            guard let value = self.cookieValue(scheme.cookie, in: cookies, now: now) else { return nil }
            let hash = InnerTubeSupport.sapisidHash(sapisid: value, origin: origin, timestamp: timestamp)
            return "\(scheme.header) \(hash)"
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    nonisolated private static func cookieValue(_ name: String, in cookies: [HTTPCookie], now: Date) -> String? {
        let valid = cookies.filter { !AuthCookies.isExpired($0, now: now) && !$0.value.isEmpty }
        let youtubeCookies = AuthCookies.cookies(valid, matching: "youtube.com")
        return (youtubeCookies.first { $0.name == name } ?? valid.first { $0.name == name })?.value
    }

    func waitForInitialCookieRestore() async -> CookieRestoreResult {
        switch self.state {
        case let .restoring(task):
            return await task.value
        case .settled(.unavailable):
            self.startRestore()
            return await self.waitForInitialCookieRestore()
        case let .settled(result):
            return result
        case .login:
            return .ready
        case let .clearing(task):
            return await task.value ? .ready : .failed
        }
    }

    func invalidateAuthCookieRestoration() async -> Bool {
        await self.cancelBackup()
        return await self.archive.denyRestore()
    }

    func clearAllData() async -> Bool {
        switch self.state {
        case let .clearing(task):
            return await task.value
        case let .restoring(task):
            task.cancel()
            _ = await task.value
            return await self.clearAllData()
        case .settled, .login:
            if self.backupTask != nil {
                await self.cancelBackup()
                return await self.clearAllData()
            }
            let task = Task { @MainActor in
                self.logger.notice("Clearing all cookies and the saved archive")
                let invalidated = await self.archive.invalidate()
                self.cookies.removeAll(where: AuthCookies.isLoginDomainCookie)
                self.stagedCookies = nil
                self.cookiesDidChange = Date()
                return !self.cookies.contains(where: AuthCookies.isLoginDomainCookie) && invalidated
            }
            self.state = .clearing(task)
            let cleared = await task.value
            self.state = .settled(cleared ? .ready : .failed)
            return cleared
        }
    }

    func beginLogin(clearingSession: Bool) async -> Bool {
        guard await self.waitForInitialCookieRestore() == .ready else { return false }
        await self.cancelBackup()
        let baseline = self.cookies.filter(AuthCookies.isLoginDomainCookie)
        guard case .settled(.ready) = self.state else { return false }
        self.state = .login(baseline: baseline)
        self.stagedCookies = nil
        guard clearingSession else { return true }
        self.logger.notice("Clearing live login cookies for reauthentication")
        guard self.removeLoginSessionCookies() else {
            _ = await self.cancelLogin()
            return false
        }
        return true
    }

    func stageLoginCookies(_ cookies: [HTTPCookie]) {
        self.stagedCookies = cookies.filter(AuthCookies.isLoginDomainCookie)
    }

    func readyLoginSession() async -> String? {
        let baseline: [HTTPCookie]
        switch self.state {
        case let .login(baselineCookies):
            baseline = baselineCookies
        case .settled(.ready):
            baseline = self.cookies.filter(AuthCookies.isLoginDomainCookie)
        default:
            return nil
        }
        guard let stagedCookies = self.stagedCookies else { return nil }
        let first = AuthCookies.validAuthCookies(stagedCookies)
        guard AuthCookies.sapisid(in: first) != nil else { return nil }
        let baselineValid = AuthCookies.validAuthCookies(baseline)
        if AuthCookies.sapisid(in: baselineValid) != nil,
           AuthCookies.fingerprint(first) == AuthCookies.fingerprint(baselineValid)
        {
            return nil
        }
        try? await Task.sleep(for: .milliseconds(50))
        guard !Task.isCancelled, let latest = self.stagedCookies else { return nil }
        switch self.state {
        case .login, .settled(.ready):
            break
        default:
            return nil
        }
        let second = AuthCookies.validAuthCookies(latest)
        guard AuthCookies.fingerprint(first) == AuthCookies.fingerprint(second) else { return nil }
        return AuthCookies.sapisid(in: second)
    }

    func commitLogin() async -> String? {
        let candidate: [HTTPCookie]
        switch self.state {
        case .login:
            candidate = self.stagedCookies ?? self.cookies
        case .settled(.ready):
            guard let stagedCookies = self.stagedCookies else { return nil }
            candidate = stagedCookies
        default:
            return nil
        }
        guard let data = AuthCookies.encodeArchive(candidate) else {
            self.logger.error("Staged login cookies have no primary YouTube session; not committing")
            return nil
        }
        guard await self.archive.allowRestore(), await self.archive.save(data) else {
            self.logger.error("Could not persist login cookies")
            return nil
        }
        switch self.state {
        case .login, .settled(.ready):
            break
        default:
            return nil
        }
        if self.stagedCookies != nil {
            self.cookies.removeAll(where: AuthCookies.isLoginDomainCookie)
            _ = Self.merging(candidate, into: &self.cookies)
        }
        self.stagedCookies = nil
        self.state = .settled(.ready)
        self.cookiesDidChange = Date()
        return AuthCookies.sapisid(in: AuthCookies.decodeArchive(data))
    }

    func cancelLogin() async -> Bool {
        guard case let .login(baseline) = self.state else {
            self.stagedCookies = nil
            return true
        }
        let now = Date()
        let expected = baseline.filter { AuthCookies.isLoginDomainCookie($0) && !AuthCookies.isExpired($0, now: now) }
        self.cookies.removeAll(where: AuthCookies.isLoginDomainCookie)
        self.cookies.append(contentsOf: expected)
        self.stagedCookies = nil
        let restored = self.cookies.filter { AuthCookies.isLoginDomainCookie($0) && !AuthCookies.isExpired($0, now: now) }
        let didRestore = AuthCookies.fingerprint(restored) == AuthCookies.fingerprint(expected)
        guard case .login = self.state else { return didRestore }
        self.state = .settled(didRestore ? .ready : .failed)
        if didRestore {
            self.cookiesDidChange = Date()
        }
        return didRestore
    }

    func switchSessionIdentity(to signinURL: URL, expectedBrandId: String?) async throws {
        try Task.checkCancellation()
        guard await self.waitForInitialCookieRestore() == .ready else {
            throw YTMusicError.authExpired
        }
        guard await self.getSAPISID() != nil else {
            throw YTMusicError.authExpired
        }
        self.logger.info("Session identity already applied natively (brand \(expectedBrandId ?? "primary"))")
    }

    func ingestResponse(_ response: HTTPURLResponse, for url: URL) {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let headerKey = key.base as? String, let headerValue = value as? String {
                fields[headerKey] = headerValue
            }
        }
        let incoming = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            .filter(AuthCookies.isLoginDomainCookie)
        guard !incoming.isEmpty else { return }
        switch self.state {
        case .login:
            if var staged = self.stagedCookies {
                _ = Self.merging(incoming, into: &staged)
                self.stagedCookies = staged
            } else {
                self.stagedCookies = incoming
            }
        case .settled(.ready):
            if Self.merging(incoming, into: &self.cookies) {
                self.cookiesDidChange = Date()
                self.scheduleBackup()
            }
        default:
            break
        }
    }

    func rotateCookiesIfNeeded(using session: URLSession) async -> Bool {
        if let rotationTask = self.rotationTask {
            return await rotationTask.value
        }
        guard Date().timeIntervalSince(self.lastRotationAttempt) >= Self.rotationInterval else { return true }
        self.pruneExpiredCookies()
        guard AuthCookies.sapisid(in: self.cookies) != nil else { return false }
        guard case .settled(.ready) = self.state else { return true }
        let task = Task { @MainActor in
            await self.performRotation(using: session)
        }
        self.rotationTask = task
        defer {
            if self.rotationTask == task {
                self.rotationTask = nil
            }
        }
        return await task.value
    }

    private func performRotation(using session: URLSession) async -> Bool {
        self.lastRotationAttempt = Date()
        let now = Date()
        guard let url = URL(string: "https://accounts.youtube.com/RotateCookies") else { return true }
        let valid = Self.rotationCookies(from: self.cookies, for: url, now: now)
        guard let cookieHeader = HTTPCookie.requestHeaderFields(with: valid)["Cookie"], !cookieHeader.isEmpty else {
            return false
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.origin, forHTTPHeaderField: "Origin")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.httpBody = Data("[000,\"-0000000000000000000\"]".utf8)
        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return true }
            guard (200 ..< 300).contains(httpResponse.statusCode) else {
                self.logger.notice("Cookie rotation returned HTTP \(httpResponse.statusCode); keeping the current session")
                return true
            }
            self.ingestResponse(httpResponse, for: url)
            return true
        } catch {
            if error is CancellationError || Task.isCancelled {
                return true
            }
            self.logger.notice("Cookie rotation failed; keeping the current session")
            return true
        }
    }

    /// Only the cookies a browser would attach to `url`: `.google.com` copies of
    /// SID/SAPISID must not ride along to `accounts.youtube.com`.
    nonisolated static func rotationCookies(from cookies: [HTTPCookie], for url: URL, now: Date = Date()) -> [HTTPCookie] {
        guard let host = url.host else { return [] }
        let valid = cookies.filter { AuthCookies.isLoginDomainCookie($0) && !AuthCookies.isExpired($0, now: now) }
        return AuthCookies.cookies(valid, matching: host)
    }

    nonisolated static func merging(_ incoming: [HTTPCookie], into target: inout [HTTPCookie], now: Date = Date()) -> Bool {
        var changed = false
        for cookie in incoming where AuthCookies.isLoginDomainCookie(cookie) {
            let key = "\(cookie.domain.lowercased())|\(cookie.path)|\(cookie.name)"
            if AuthCookies.isExpired(cookie, now: now) {
                if let index = target.firstIndex(where: { "\($0.domain.lowercased())|\($0.path)|\($0.name)" == key }) {
                    target.remove(at: index)
                    changed = true
                }
                continue
            }
            if let index = target.firstIndex(where: { "\($0.domain.lowercased())|\($0.path)|\($0.name)" == key }) {
                if target[index].value != cookie.value {
                    target[index] = cookie
                    changed = true
                }
            } else {
                target.append(cookie)
                changed = true
            }
        }
        return changed
    }

    private func pruneExpiredCookies() {
        let now = Date()
        self.cookies.removeAll { AuthCookies.isExpired($0, now: now) }
    }

    @discardableResult
    private func removeLoginSessionCookies() -> Bool {
        self.cookies.removeAll(where: AuthCookies.isLoginSessionCookie)
        return !self.cookies.contains(where: AuthCookies.isLoginSessionCookie)
    }

    private func scheduleBackup() {
        guard case .settled(.ready) = self.state else { return }
        self.backupTask?.cancel()
        self.backupTask = Task { @MainActor in
            try? await Task.sleep(for: Self.backupDelay)
            guard !Task.isCancelled else { return }
            await self.backup()
        }
    }

    private func backup() async {
        guard case .settled(.ready) = self.state else { return }
        guard let data = AuthCookies.encodeArchive(self.cookies) else {
            self.logger.notice("Live cookies have no primary YouTube session; keeping the last archive")
            return
        }
        _ = await self.archive.save(data)
    }

    private func cancelBackup() async {
        let task = self.backupTask
        self.backupTask = nil
        task?.cancel()
        await task?.value
    }

    private func startRestore() {
        guard case .settled = self.state else { return }
        self.state = .restoring(Task { @MainActor in
            let result = await self.restore()
            if case .restoring = self.state {
                self.state = .settled(result)
            }
            return result
        })
    }

    private func restore() async -> CookieRestoreResult {
        switch await self.archive.decision() {
        case .unavailable:
            self.logger.error("Saved sign-in data is unreadable; preserving cookies for retry")
            return .unavailable
        case .denied:
            self.logger.notice("Cookie restoration is denied; clearing the archive and live login cookies")
            let invalidated = await self.archive.invalidate()
            return self.removeLoginSessionCookies() && invalidated ? .ready : .failed
        case .allowed(nil):
            return .ready
        case let .allowed(data?):
            return await self.restoreArchive(data)
        }
    }

    private func restoreArchive(_ data: Data) async -> CookieRestoreResult {
        let archived = AuthCookies.validAuthCookies(AuthCookies.decodeArchive(data))
        guard AuthCookies.sapisid(in: archived) != nil else { return await self.quarantine() }
        guard self.removeLoginSessionCookies() else { return .failed }
        self.logger.notice("Replacing live login cookies with \(archived.count) archived cookies")
        _ = Self.merging(archived, into: &self.cookies)
        let live = AuthCookies.validAuthCookies(self.cookies)
        guard AuthCookies.fingerprint(live) == AuthCookies.fingerprint(archived) else { return await self.quarantine() }
        return .ready
    }

    private func quarantine() async -> CookieRestoreResult {
        self.logger.error("Cookie archive is not restorable; denying restoration")
        _ = await self.archive.denyRestore()
        _ = self.removeLoginSessionCookies()
        return .failed
    }
}

typealias WebKitManager = NativeCookieStore
