import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
struct StreamResolverTests {
    // MARK: - secondHostURL (pure)

    @Test
    func secondHostURLFromQueryParameters() {
        let url = URL(string:
            "https://rr1---sn-aaa.googlevideo.com/videoplayback?mn=sn-aaa,sn-bbb&fvip=3&id=abc")!
        let second = StreamResolver.secondHostURL(for: url)
        #expect(second?.host == "rr3---sn-bbb.googlevideo.com")
        #expect(second?.path == "/videoplayback")
    }

    @Test
    func secondHostURLFromHLSPathParameters() {
        let url = URL(string:
            "https://rr2---sn-aaa.googlevideo.com/mn/sn-aaa%2Csn-bbb/fvip/3/playlist.m3u8")!
        let second = StreamResolver.secondHostURL(for: url)
        #expect(second?.host == "rr3---sn-bbb.googlevideo.com")
        #expect(second?.path.hasSuffix("/playlist.m3u8") == true)
    }

    @Test
    func secondHostURLFromHLSPathWithLowercaseEscape() {
        let url = URL(string:
            "https://rr2---sn-aaa.googlevideo.com/mn/sn-aaa%2csn-bbb/fvip/5/segment.ts")!
        #expect(StreamResolver.secondHostURL(for: url)?.host == "rr5---sn-bbb.googlevideo.com")
    }

    @Test
    func secondHostURLNilWhenOnlyOneCluster() {
        let query = URL(string:
            "https://rr1---sn-aaa.googlevideo.com/videoplayback?mn=sn-aaa&fvip=3")!
        #expect(StreamResolver.secondHostURL(for: query) == nil)

        let path = URL(string:
            "https://rr1---sn-aaa.googlevideo.com/mn/sn-aaa/fvip/3/playlist.m3u8")!
        #expect(StreamResolver.secondHostURL(for: path) == nil)
    }

    @Test
    func secondHostURLNilForInvalidOrForeignURLs() {
        // Not a googlevideo host.
        let foreign = URL(string: "https://example.com/videoplayback?mn=sn-aaa,sn-bbb&fvip=3")!
        #expect(StreamResolver.secondHostURL(for: foreign) == nil)

        // No mn/fvip at all.
        let bare = URL(string: "https://rr1---sn-aaa.googlevideo.com/videoplayback")!
        #expect(StreamResolver.secondHostURL(for: bare) == nil)

        // Non-numeric fvip.
        let badServer = URL(string:
            "https://rr1---sn-aaa.googlevideo.com/videoplayback?mn=sn-aaa,sn-bbb&fvip=x")!
        #expect(StreamResolver.secondHostURL(for: badServer) == nil)

        // Second cluster is not an sn- host.
        let badCluster = URL(string:
            "https://rr1---sn-aaa.googlevideo.com/videoplayback?mn=sn-aaa,other&fvip=3")!
        #expect(StreamResolver.secondHostURL(for: badCluster) == nil)

        // Already on the second host.
        let already = URL(string:
            "https://rr3---sn-bbb.googlevideo.com/videoplayback?mn=sn-aaa,sn-bbb&fvip=3")!
        #expect(StreamResolver.secondHostURL(for: already) == nil)
    }

    // MARK: - Live resolution

    /// Live integration: anonymous VISIONOS resolution of a well-known public
    /// video must yield a playable googlevideo URL for the full track.
    @Test(.timeLimit(.minutes(3)))
    func liveResolveAudioReturnsPlayableVisionOSStream() async throws {
        let stream = try await StreamResolver.shared.resolveAudio(
            videoId: "dQw4w9WgXcQ",
            preferHighQuality: false,
            authProvider: { nil }
        )
        #expect(stream.videoId == "dQw4w9WgXcQ")
        #expect(stream.source == .visionOS || stream.source == .visionOSHLS)
        #expect(stream.isHLS == (stream.source == .visionOSHLS))
        #expect(!stream.audioURL.absoluteString.isEmpty)
        #expect(stream.audioURL.host?.hasSuffix(".googlevideo.com") == true)
        #expect(!stream.userAgent.isEmpty)
        #expect(stream.headers["User-Agent"] == stream.userAgent)
        // Rick Astley's "Never Gonna Give You Up" is 213 s long.
        #expect(stream.durationSeconds != nil)
        #expect((stream.durationSeconds ?? 0) > 180)
    }

    // MARK: - JSC challenge solver (pure helpers)

    @Test
    func playerIdExtraction() {
        #expect(JSCChallengeSolver.playerId(from: "...player/5203c085/player_ias...") == "5203c085")
        #expect(JSCChallengeSolver.playerId(from: "...player\\abcd1234\\base.js...") == "abcd1234")
        #expect(JSCChallengeSolver.playerId(from: "no player here") == nil)
        #expect(JSCChallengeSolver.playerId(from: "player/zzzzzzzz/") == nil)
    }

    @Test
    func signatureTimestampExtraction() {
        #expect(JSCChallengeSolver.signatureTimestamp(from: "signatureTimestamp:20732,") == 20732)
        #expect(JSCChallengeSolver.signatureTimestamp(from: "sts: 12345") == 12345)
        #expect(JSCChallengeSolver.signatureTimestamp(from: "nothing here") == nil)
    }

    @Test
    func solveWithNoChallengesIsIdentity() async throws {
        let solved = try await JSCChallengeSolver.shared.solve(nChallenge: nil, sigChallenge: nil)
        #expect(solved.n == nil)
        #expect(solved.sig == nil)
    }

    // MARK: - JSC challenge solver (live)

    /// Locates a bundled EJS solver script. The test target has no resources
    /// of its own, so `Bundle.module` here is the test bundle — the Songeet
    /// executable's resource bundle is found among the loaded bundles, with
    /// the built `.build/debug` bundle and the source tree as fallbacks
    /// (mirroring the candidates `JSCChallengeSolver` itself tries).
    private func bundledSolverURL(_ name: String) -> URL? {
        let bundles = Bundle.allBundles + [Bundle.main]
        for bundle in bundles {
            for subdirectory in ["EJS", "Resources/EJS"] {
                if let url = bundle.url(forResource: name, withExtension: "js", subdirectory: subdirectory) {
                    return url
                }
            }
            if let url = bundle.url(forResource: name, withExtension: "js") {
                return url
            }
        }
        // <root>/Tests/SongeetTests/StreamResolverTests.swift → <root>
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURL = root.appendingPathComponent("Sources/Sangeet/Resources/EJS/\(name).js")
        if FileManager.default.fileExists(atPath: sourceURL.path) {
            return sourceURL
        }
        let buildDebug = root.appendingPathComponent(".build/debug", isDirectory: true)
        if let enumerator = FileManager.default.enumerator(at: buildDebug, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "\(name).js" {
                return url
            }
        }
        return nil
    }

    @Test
    func bundledSolverScriptsArePresent() throws {
        // lib is ~150 KB of polyfills; core is a compact ~8 KB dispatcher.
        for (name, minimumCount) in ["yt.solver.lib.min": 10_000, "yt.solver.core.min": 1_000] {
            let url = try #require(bundledSolverURL(name), "bundled \(name).js not found")
            let script = try String(contentsOf: url, encoding: .utf8)
            #expect(script.count > minimumCount, "\(name).js looks truncated: \(script.count) chars")
        }
    }

    /// Live: preparing downloads/preprocesses the current player with the
    /// bundled EJS solver, and solving transforms an `n` challenge.
    @Test(.timeLimit(.minutes(5)))
    func liveSolverPreparesAndSolvesChallenge() async throws {
        let (playerId, signatureTimestamp) = try await JSCChallengeSolver.shared.prepare()
        #expect(playerId.count == 8)
        let isHexPlayerId = playerId.allSatisfy { $0.isHexDigit }
        #expect(isHexPlayerId)
        #expect(signatureTimestamp > 0)
        #expect(await JSCChallengeSolver.shared.isPrepared())

        let challenge = "testNChallenge123"
        let solved = try await JSCChallengeSolver.shared.solve(
            nChallenge: challenge, sigChallenge: nil
        )
        let solvedN = try #require(solved.n, "solver returned no n solution")
        #expect(!solvedN.isEmpty)
        #expect(solvedN != challenge)
        #expect(solved.sig == nil)
    }

    // MARK: - PlaybackReporter no-op smoke tests

    @Test
    func playbackReporterNoOpsWithoutAuth() async {
        // No tracking URLs: must return without pinging anything.
        await PlaybackReporter.shared.reportPlaybackStart(
            videoId: "dQw4w9WgXcQ",
            tracking: nil,
            durationSeconds: 213,
            authProvider: { nil }
        )
        // Tracking URL but signed out: still a no-op.
        await PlaybackReporter.shared.reportPlaybackStart(
            videoId: "dQw4w9WgXcQ",
            tracking: PlaybackTrackingURLs(
                playbackURL: URL(string: "https://www.youtube.com/api/stats/playback"),
                watchtimeURL: URL(string: "https://www.youtube.com/api/stats/watchtime")
            ),
            durationSeconds: 213,
            authProvider: { nil }
        )
        await PlaybackReporter.shared.stopReporting(videoId: "dQw4w9WgXcQ", authProvider: { nil })
    }
}
