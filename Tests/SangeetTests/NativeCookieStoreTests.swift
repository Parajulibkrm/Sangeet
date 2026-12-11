import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
@MainActor
struct NativeCookieStoreTests {
    // MARK: - Helpers

    private func makeCookie(
        name: String,
        value: String,
        domain: String = ".youtube.com",
        path: String = "/",
        expires: Date = Date().addingTimeInterval(3600)
    ) -> HTTPCookie {
        // Build via Set-Cookie parsing: the property-dictionary initializer is
        // brittle across SDKs (and rejects __Secure- cookies without Secure).
        let fields = [
            "Set-Cookie": "\(name)=\(value); Domain=\(domain); Path=\(path); "
                + "Expires=\(httpDateString(expires)); Secure",
        ]
        let url = URL(string: "https://music.youtube.com/")!
        guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            .first(where: { $0.name == name })
        else {
            Issue.record("Failed to create test cookie \(name)")
            fatalError("Failed to create test cookie \(name)")
        }
        return cookie
    }

    private func httpDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        return formatter.string(from: date)
    }

    /// A minimal signed-in cookie set on `.youtube.com`.
    private func loginCookies(sapisid: String) -> [HTTPCookie] {
        [
            makeCookie(name: "SAPISID", value: sapisid),
            makeCookie(name: "__Secure-3PAPISID", value: sapisid),
            makeCookie(name: "SID", value: "sid-\(sapisid)"),
        ]
    }

    /// Drives a store through begin → stage → commit and returns the commit result.
    @discardableResult
    private func commitLoginCookies(
        _ cookies: [HTTPCookie],
        to store: NativeCookieStore,
        clearingSession: Bool = false
    ) async -> String? {
        guard await store.beginLogin(clearingSession: clearingSession) else { return nil }
        store.stageLoginCookies(cookies)
        return await store.commitLogin()
    }

    // MARK: - Restore flow

    @Test
    func emptyStoreRestoresToReadyWithNoCookies() async {
        let store = NativeCookieStore.makeTestInstance()
        #expect(await store.waitForInitialCookieRestore() == .ready)
        #expect(await store.allCookies().isEmpty)
        #expect(await store.getSAPISID() == nil)
    }

    @Test
    func emptyCredentialStoreRestoresToReadyOnFreshInstance() async {
        let credentialStore = CredentialStore.inMemory()
        let store = NativeCookieStore(credentialStore: credentialStore, startsRestore: true)
        #expect(await store.waitForInitialCookieRestore() == .ready)
        #expect(await store.getSAPISID() == nil)
        #expect(await store.allCookies().isEmpty)
    }

    @Test
    func committedArchiveRoundTripsAcrossFreshStoreInstance() async {
        let credentialStore = CredentialStore.inMemory()
        let first = NativeCookieStore.makeTestInstance(credentialStore: credentialStore)

        let committed = await commitLoginCookies(loginCookies(sapisid: "round-trip-sapisid"), to: first)
        #expect(committed == "round-trip-sapisid")

        // The archive was persisted and decodes back to a restorable session.
        guard case let .data(archiveData) = credentialStore.read(.archive) else {
            Issue.record("Expected a persisted cookie archive after commitLogin")
            return
        }
        #expect(!archiveData.isEmpty)
        #expect(AuthCookies.sapisid(in: AuthCookies.decodeArchive(archiveData)) == "round-trip-sapisid")

        // A fresh store over the same credential store restores it.
        let second = NativeCookieStore(credentialStore: credentialStore, startsRestore: true)
        #expect(await second.waitForInitialCookieRestore() == .ready)
        #expect(await second.getSAPISID() == "round-trip-sapisid")
        let material = await second.authMaterial(for: "youtube.com")
        #expect(material.sapisid == "round-trip-sapisid")
        #expect(material.cookieHeader?.contains("SAPISID=round-trip-sapisid") == true)
    }

    // MARK: - Rotation

    @Test
    func rotationSendsOnlyCookiesScopedToTheRotationHost() {
        let youtubeSID = makeCookie(name: "SID", value: "yt-sid")
        let googleSID = makeCookie(name: "SID", value: "google-sid", domain: ".google.com")
        let googleSAPISID = makeCookie(name: "SAPISID", value: "google-sapisid", domain: ".google.com")
        let expired = makeCookie(name: "HSID", value: "old", expires: Date().addingTimeInterval(-60))
        let url = URL(string: "https://accounts.youtube.com/RotateCookies")!

        let sent = NativeCookieStore.rotationCookies(from: [youtubeSID, googleSID, googleSAPISID, expired], for: url)

        #expect(sent.map(\.value) == ["yt-sid"])
    }

    // MARK: - Login flow

    @Test
    func loginFlowCommitsStagedSessionAndReturnsSAPISID() async {
        let credentialStore = CredentialStore.inMemory()
        let store = NativeCookieStore.makeTestInstance(credentialStore: credentialStore)

        #expect(await store.beginLogin(clearingSession: false))
        store.stageLoginCookies(loginCookies(sapisid: "login-flow-sapisid"))

        #expect(await store.readyLoginSession() == "login-flow-sapisid")
        #expect(await store.commitLogin() == "login-flow-sapisid")

        #expect(await store.getSAPISID() == "login-flow-sapisid")
        #expect(await store.waitForInitialCookieRestore() == .ready)
        if case .missing = credentialStore.read(.archive) {
            Issue.record("commitLogin should have persisted a cookie archive")
        }
    }

    @Test
    func readyLoginSessionRejectsStagedCookiesWithoutSAPISID() async {
        let store = NativeCookieStore.makeTestInstance()
        #expect(await store.beginLogin(clearingSession: false))
        store.stageLoginCookies([makeCookie(name: "SID", value: "only-sid")])
        #expect(await store.readyLoginSession() == nil)
    }

    @Test
    func cancelLoginRestoresBaselineCookies() async {
        let store = NativeCookieStore.makeTestInstance()

        // Establish a baseline session.
        let baseline = await commitLoginCookies(loginCookies(sapisid: "baseline-sapisid"), to: store)
        #expect(baseline == "baseline-sapisid")

        // Start a new login, stage different cookies, then cancel.
        #expect(await store.beginLogin(clearingSession: false))
        store.stageLoginCookies(loginCookies(sapisid: "replacement-sapisid"))
        #expect(await store.readyLoginSession() == "replacement-sapisid")

        #expect(await store.cancelLogin())
        #expect(await store.getSAPISID() == "baseline-sapisid")

        // Staged cookies were discarded: nothing left to commit.
        #expect(await store.commitLogin() == nil)
        #expect(await store.getSAPISID() == "baseline-sapisid")
    }

    @Test
    func cancelLoginAfterClearingSessionRestoresBaseline() async {
        let store = NativeCookieStore.makeTestInstance()

        _ = await commitLoginCookies(loginCookies(sapisid: "kept-sapisid"), to: store)
        #expect(await store.getSAPISID() == "kept-sapisid")

        // Clearing the live session for re-authentication drops the session cookies...
        #expect(await store.beginLogin(clearingSession: true))
        #expect(await store.getSAPISID() == nil)

        // ...but cancelling brings the baseline back.
        store.stageLoginCookies(loginCookies(sapisid: "abandoned-sapisid"))
        #expect(await store.cancelLogin())
        #expect(await store.getSAPISID() == "kept-sapisid")
    }

    // MARK: - Auth material & header

    @Test
    func authMaterialCountsMatchingDomainCookies() async {
        let store = NativeCookieStore.makeTestInstance()
        _ = await commitLoginCookies(loginCookies(sapisid: "material-sapisid"), to: store)

        let youtube = await store.authMaterial(for: "youtube.com")
        #expect(youtube.totalCookieCount == 3)
        #expect(youtube.domainCookieCount == 3)
        #expect(youtube.sapisid == "material-sapisid")
        #expect(youtube.cookieHeader?.contains("SAPISID=material-sapisid") == true)
        #expect(youtube.cookieHeader?.contains("SID=sid-material-sapisid") == true)

        // Subdomains match the parent-domain cookies too.
        let music = await store.authMaterial(for: "music.youtube.com")
        #expect(music.domainCookieCount == 3)
        #expect(music.sapisid == "material-sapisid")

        let unrelated = await store.authMaterial(for: "example.com")
        #expect(unrelated.totalCookieCount == 3)
        #expect(unrelated.domainCookieCount == 0)
        #expect(unrelated.cookieHeader == nil)
        #expect(unrelated.sapisid == nil)
    }

    @Test
    func authMaterialPrefersSecure3PSAPISID() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cookies = [
            makeCookie(name: "SAPISID", value: "plain-value", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "__Secure-3PAPISID", value: "secure-value", expires: now.addingTimeInterval(3600)),
        ]
        let material = NativeCookieStore.authMaterial(from: cookies, domain: "youtube.com", now: now)
        #expect(material.sapisid == "secure-value")
        #expect(material.domainCookieCount == 2)
    }

    @Test
    func authMaterialExcludesExpiredCookies() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cookies = [
            makeCookie(name: "SAPISID", value: "expired-value", expires: now.addingTimeInterval(-60)),
            makeCookie(name: "SID", value: "live-value", expires: now.addingTimeInterval(3600)),
        ]
        let material = NativeCookieStore.authMaterial(from: cookies, domain: "youtube.com", now: now)
        #expect(material.totalCookieCount == 1)
        #expect(material.domainCookieCount == 1)
        #expect(material.sapisid == nil)
        #expect(material.cookieHeader?.contains("SID=live-value") == true)
    }

    @Test
    func authHeaderFormatsAllThreeHashes() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let origin = "https://music.youtube.com"
        let cookies = [
            makeCookie(name: "SAPISID", value: "sap-value", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "__Secure-1PAPISID", value: "onep-value", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "__Secure-3PAPISID", value: "threep-value", expires: now.addingTimeInterval(3600)),
        ]
        let timestamp = Int(now.timeIntervalSince1970)
        let expected = [
            "SAPISIDHASH \(InnerTubeSupport.sapisidHash(sapisid: "sap-value", origin: origin, timestamp: timestamp))",
            "SAPISID1PHASH \(InnerTubeSupport.sapisidHash(sapisid: "onep-value", origin: origin, timestamp: timestamp))",
            "SAPISID3PHASH \(InnerTubeSupport.sapisidHash(sapisid: "threep-value", origin: origin, timestamp: timestamp))",
        ].joined(separator: " ")

        #expect(NativeCookieStore.authHeader(from: cookies, origin: origin, now: now) == expected)
    }

    @Test
    func authHeaderOmitsMissingAndExpiredCookies() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let origin = "https://music.youtube.com"
        let cookies = [
            makeCookie(name: "SAPISID", value: "sap-value", expires: now.addingTimeInterval(3600)),
            makeCookie(name: "__Secure-3PAPISID", value: "expired-value", expires: now.addingTimeInterval(-60)),
        ]
        let header = NativeCookieStore.authHeader(from: cookies, origin: origin, now: now)
        #expect(header?.hasPrefix("SAPISIDHASH ") == true)
        #expect(header?.contains("SAPISID1PHASH") == false)
        #expect(header?.contains("SAPISID3PHASH") == false)

        #expect(NativeCookieStore.authHeader(from: [], origin: origin, now: now) == nil)
    }

    @Test
    func instanceAuthHeaderContainsAllHashPrefixes() async {
        let store = NativeCookieStore.makeTestInstance()
        let cookies = [
            makeCookie(name: "SAPISID", value: "header-sap"),
            makeCookie(name: "__Secure-1PAPISID", value: "header-1p"),
            makeCookie(name: "__Secure-3PAPISID", value: "header-3p"),
        ]
        _ = await commitLoginCookies(cookies, to: store)

        let header = store.authHeader(for: "https://music.youtube.com")
        #expect(header?.contains("SAPISIDHASH ") == true)
        #expect(header?.contains("SAPISID1PHASH ") == true)
        #expect(header?.contains("SAPISID3PHASH ") == true)
    }

    // MARK: - ingestResponse

    private func response(for urlString: String, setCookie: String) -> (HTTPURLResponse, URL) {
        let url = URL(string: urlString)!
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Set-Cookie": setCookie]
        )!
        return (response, url)
    }

    @Test
    func ingestResponseMergesYouTubeSetCookie() async {
        let store = NativeCookieStore.makeTestInstance()
        let expiry = httpDateString(Date().addingTimeInterval(3600))
        let (response, url) = response(
            for: "https://music.youtube.com/browse",
            setCookie: "SAPISID=ingested-sapisid; Domain=.youtube.com; Path=/; Expires=\(expiry); Secure"
        )
        store.ingestResponse(response, for: url)
        #expect(await store.getSAPISID() == "ingested-sapisid")
        #expect(await store.allCookies().contains { $0.name == "SAPISID" && $0.value == "ingested-sapisid" })
    }

    @Test
    func ingestResponseIgnoresUnrelatedDomains() async {
        let store = NativeCookieStore.makeTestInstance()
        let expiry = httpDateString(Date().addingTimeInterval(3600))
        let (response, url) = response(
            for: "https://example.com/login",
            setCookie: "SAPISID=foreign-sapisid; Domain=.example.com; Path=/; Expires=\(expiry); Secure"
        )
        store.ingestResponse(response, for: url)
        #expect(await store.getSAPISID() == nil)
        #expect(await store.allCookies().isEmpty)
    }

    @Test
    func ingestResponseDuringLoginStagesInsteadOfMergingLive() async {
        let store = NativeCookieStore.makeTestInstance()
        _ = await commitLoginCookies(loginCookies(sapisid: "live-sapisid"), to: store)

        #expect(await store.beginLogin(clearingSession: false))
        let expiry = httpDateString(Date().addingTimeInterval(3600))
        let (response, url) = response(
            for: "https://music.youtube.com/browse",
            setCookie: "SAPISID=staged-sapisid; Domain=.youtube.com; Path=/; Expires=\(expiry); Secure"
        )
        store.ingestResponse(response, for: url)

        // Live cookies are untouched while a login is in progress.
        #expect(await store.getSAPISID() == "live-sapisid")
        // The staged cookie is committable.
        #expect(await store.commitLogin() == "staged-sapisid")
        #expect(await store.getSAPISID() == "staged-sapisid")
    }

    // MARK: - clearAllData

    @Test
    func clearAllDataWipesCookiesAndPreventsStaleRestore() async {
        let credentialStore = CredentialStore.inMemory()
        let store = NativeCookieStore.makeTestInstance(credentialStore: credentialStore)
        _ = await commitLoginCookies(loginCookies(sapisid: "to-be-cleared"), to: store)
        #expect(await store.getSAPISID() == "to-be-cleared")

        #expect(await store.clearAllData())
        #expect(await store.getSAPISID() == nil)
        #expect(await store.allCookies().isEmpty)
        if case .data = credentialStore.read(.archive) {
            Issue.record("clearAllData should have deleted the persisted archive")
        }

        // A fresh store must not resurrect the cleared session.
        let fresh = NativeCookieStore(credentialStore: credentialStore, startsRestore: true)
        #expect(await fresh.waitForInitialCookieRestore() == .ready)
        #expect(await fresh.getSAPISID() == nil)
        #expect(await fresh.allCookies().isEmpty)
    }
}
