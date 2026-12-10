import Foundation
import Testing

@testable import Sangeet

@Suite(.serialized)
@MainActor
struct DownloadsAndCacheTests {
    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @discardableResult
    private func writeSourceFile(in directory: URL, name: String, payload: Data) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try payload.write(to: url)
        return url
    }

    private func makeSong(videoId: String, title: String) -> Song {
        Song(
            id: videoId,
            title: title,
            artists: [Artist.inline(name: "Test Artist")],
            videoId: videoId
        )
    }

    private func directoryContainsFile(withContents payload: Data, in directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey]
        ) else { return false }
        for case let fileURL as URL in enumerator {
            if let data = try? Data(contentsOf: fileURL), data == payload {
                return true
            }
        }
        return false
    }

    // MARK: - LocalTrackCache

    @Test
    func localTrackCacheStoreRoundTripPreservesMetadata() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payload = Data(repeating: 0xAB, count: 1024)
        let sourceURL = try writeSourceFile(in: sourceDir, name: "source.m4a", payload: payload)

        let cache = LocalTrackCache(directory: dir, maxDiskBytes: 10_000_000)
        _ = try await cache.store(
            videoId: "abc123",
            from: sourceURL,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )

        let cachedOpt = await cache.cachedTrack(for: "abc123")
        let cached = try #require(cachedOpt)
        #expect(cached.bitrateKbps == 256)
        #expect(cached.codecLabel == "AAC")
        #expect(cached.loudnessDB == Float(-14))
        #expect(cached.fileSizeBytes == Int64(payload.count))
        #expect(FileManager.default.fileExists(atPath: cached.fileURL.path))
        #expect(try Data(contentsOf: cached.fileURL) == payload)
        #expect(directoryContainsFile(withContents: payload, in: dir))
        #expect(await cache.cachedCount() == 1)
        #expect(await cache.diskUsageBytes() == Int64(payload.count))
    }

    @Test
    func localTrackCacheEvictsLeastRecentlyAccessedTrackPastMaxDiskBytes() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payloadA = Data(repeating: 0xA1, count: 1000)
        let payloadB = Data(repeating: 0xB2, count: 1000)
        let payloadC = Data(repeating: 0xC3, count: 1000)
        let sourceA = try writeSourceFile(in: sourceDir, name: "a.m4a", payload: payloadA)
        let sourceB = try writeSourceFile(in: sourceDir, name: "b.m4a", payload: payloadB)
        let sourceC = try writeSourceFile(in: sourceDir, name: "c.m4a", payload: payloadC)

        // Room for two 1000-byte tracks, but not three.
        let cache = LocalTrackCache(directory: dir, maxDiskBytes: 2500)
        _ = try await cache.store(videoId: "trackA", from: sourceA, bitrateKbps: 128, codecLabel: "AAC", loudnessDB: -14)
        try await Task.sleep(for: .milliseconds(15))
        _ = try await cache.store(videoId: "trackB", from: sourceB, bitrateKbps: 128, codecLabel: "AAC", loudnessDB: -14)
        try await Task.sleep(for: .milliseconds(15))

        // Refresh trackA so trackB becomes the least-recently-accessed entry.
        let refreshedA = await cache.cachedTrack(for: "trackA")
        #expect(refreshedA != nil)
        try await Task.sleep(for: .milliseconds(15))

        _ = try await cache.store(videoId: "trackC", from: sourceC, bitrateKbps: 128, codecLabel: "AAC", loudnessDB: -14)

        #expect(await cache.cachedTrack(for: "trackB") == nil)
        #expect(await cache.cachedTrack(for: "trackA") != nil)
        #expect(await cache.cachedTrack(for: "trackC") != nil)
        #expect(await cache.cachedCount() == 2)
        #expect(await cache.diskUsageBytes() == 2000)
        #expect(!directoryContainsFile(withContents: payloadB, in: dir))
        #expect(directoryContainsFile(withContents: payloadA, in: dir))
        #expect(directoryContainsFile(withContents: payloadC, in: dir))
    }

    @Test
    func localTrackCacheSetMaxDiskBytesZeroClearsCache() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payload = Data(repeating: 0xCD, count: 512)
        let sourceURL = try writeSourceFile(in: sourceDir, name: "source.m4a", payload: payload)

        let cache = LocalTrackCache(directory: dir, maxDiskBytes: 10_000_000)
        _ = try await cache.store(videoId: "abc123", from: sourceURL, bitrateKbps: 128, codecLabel: "AAC", loudnessDB: -9)
        #expect(await cache.cachedCount() == 1)

        await cache.setMaxDiskBytes(0)

        #expect(await cache.cachedCount() == 0)
        #expect(await cache.diskUsageBytes() == 0)
        #expect(await cache.cachedTrack(for: "abc123") == nil)
        #expect(!directoryContainsFile(withContents: payload, in: dir))
    }

    @Test
    func localTrackCacheClearAllEmptiesDirectoryAndIndex() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payloadA = Data(repeating: 0xE1, count: 700)
        let payloadB = Data(repeating: 0xE2, count: 900)
        let sourceA = try writeSourceFile(in: sourceDir, name: "a.m4a", payload: payloadA)
        let sourceB = try writeSourceFile(in: sourceDir, name: "b.m4a", payload: payloadB)

        let cache = LocalTrackCache(directory: dir, maxDiskBytes: 10_000_000)
        _ = try await cache.store(videoId: "trackA", from: sourceA, bitrateKbps: 256, codecLabel: "AAC", loudnessDB: -14)
        _ = try await cache.store(videoId: "trackB", from: sourceB, bitrateKbps: 256, codecLabel: "Opus", loudnessDB: -11)
        #expect(await cache.cachedCount() == 2)

        await cache.clearAll()

        #expect(await cache.cachedCount() == 0)
        #expect(await cache.diskUsageBytes() == 0)
        #expect(await cache.cachedTrack(for: "trackA") == nil)
        #expect(await cache.cachedTrack(for: "trackB") == nil)
        #expect(!directoryContainsFile(withContents: payloadA, in: dir))
        #expect(!directoryContainsFile(withContents: payloadB, in: dir))
    }

    // MARK: - TrackDownloadManager

    @Test
    func trackDownloadManagerRegisterDownloadedFileSavesTrackAndIndex() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payload = Data(repeating: 0xCD, count: 2048)
        let sourceURL = try writeSourceFile(in: sourceDir, name: "download.m4a", payload: payload)
        let song = makeSong(videoId: "vid1", title: "Song One")

        let manager = TrackDownloadManager(directory: dir)
        _ = try manager.registerDownloadedFile(
            song: song,
            from: sourceURL,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )

        #expect(manager.isDownloaded("vid1"))
        #expect(manager.tracks.count == 1)
        #expect(manager.totalDiskBytes == Int64(payload.count))

        let indexURL = dir.appendingPathComponent("index.json")
        #expect(FileManager.default.fileExists(atPath: indexURL.path))

        let localURL = try #require(manager.localFileURL(for: "vid1"))
        #expect(FileManager.default.fileExists(atPath: localURL.path))
        #expect(try Data(contentsOf: localURL) == payload)
    }

    @Test
    func trackDownloadManagerReloadRestoresPersistedTracks() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payloadA = Data(repeating: 0xF1, count: 1500)
        let payloadB = Data(repeating: 0xF2, count: 2500)
        let sourceA = try writeSourceFile(in: sourceDir, name: "a.m4a", payload: payloadA)
        let sourceB = try writeSourceFile(in: sourceDir, name: "b.m4a", payload: payloadB)

        let manager = TrackDownloadManager(directory: dir)
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid1", title: "Song One"),
            from: sourceA,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid2", title: "Song Two"),
            from: sourceB,
            bitrateKbps: 128,
            codecLabel: "Opus",
            loudnessDB: -11
        )
        #expect(manager.tracks.count == 2)

        let reloaded = TrackDownloadManager(directory: dir)
        #expect(reloaded.tracks.count == 2)
        #expect(reloaded.isDownloaded("vid1"))
        #expect(reloaded.isDownloaded("vid2"))
        #expect(reloaded.totalDiskBytes == Int64(payloadA.count + payloadB.count))

        let localURL = try #require(reloaded.localFileURL(for: "vid2"))
        #expect(FileManager.default.fileExists(atPath: localURL.path))
        #expect(try Data(contentsOf: localURL) == payloadB)
    }

    @Test
    func trackDownloadManagerRemoveDownloadDeletesFileAndUpdatesTotals() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payloadA = Data(repeating: 0x11, count: 1200)
        let payloadB = Data(repeating: 0x22, count: 800)
        let sourceA = try writeSourceFile(in: sourceDir, name: "a.m4a", payload: payloadA)
        let sourceB = try writeSourceFile(in: sourceDir, name: "b.m4a", payload: payloadB)

        let manager = TrackDownloadManager(directory: dir)
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid1", title: "Song One"),
            from: sourceA,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid2", title: "Song Two"),
            from: sourceB,
            bitrateKbps: 128,
            codecLabel: "AAC",
            loudnessDB: -14
        )

        let removedPath = try #require(manager.localFileURL(for: "vid1")).path
        #expect(FileManager.default.fileExists(atPath: removedPath))

        manager.removeDownload(videoId: "vid1")

        #expect(!manager.isDownloaded("vid1"))
        #expect(manager.localFileURL(for: "vid1") == nil)
        #expect(!FileManager.default.fileExists(atPath: removedPath))
        #expect(manager.tracks.count == 1)
        #expect(manager.totalDiskBytes == Int64(payloadB.count))
        #expect(manager.isDownloaded("vid2"))
    }

    @Test
    func trackDownloadManagerClearAllDownloadsRemovesEverything() throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let payloadA = Data(repeating: 0x33, count: 1100)
        let payloadB = Data(repeating: 0x44, count: 1300)
        let sourceA = try writeSourceFile(in: sourceDir, name: "a.m4a", payload: payloadA)
        let sourceB = try writeSourceFile(in: sourceDir, name: "b.m4a", payload: payloadB)

        let manager = TrackDownloadManager(directory: dir)
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid1", title: "Song One"),
            from: sourceA,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )
        _ = try manager.registerDownloadedFile(
            song: makeSong(videoId: "vid2", title: "Song Two"),
            from: sourceB,
            bitrateKbps: 256,
            codecLabel: "AAC",
            loudnessDB: -14
        )
        #expect(manager.tracks.count == 2)

        manager.clearAllDownloads()

        #expect(manager.tracks.isEmpty)
        #expect(manager.totalDiskBytes == 0)
        #expect(!manager.isDownloaded("vid1"))
        #expect(!manager.isDownloaded("vid2"))
        #expect(manager.localFileURL(for: "vid1") == nil)
        #expect(manager.localFileURL(for: "vid2") == nil)
        #expect(!directoryContainsFile(withContents: payloadA, in: dir))
        #expect(!directoryContainsFile(withContents: payloadB, in: dir))
    }

    // MARK: - URLHandler

    @Test
    func urlHandlerParsesAllSchemesIdentically() throws {
        var parsed: [URLHandler.ParsedContent?] = []
        for scheme in ["sangeet", "songeet", "kaset"] {
            let url = try #require(URL(string: "\(scheme)://play?v=abc123"))
            let result = URLHandler.parse(url)
            #expect(result == .song(videoId: "abc123"))
            parsed.append(result)
        }
        #expect(parsed.count == 3)
        #expect(parsed[0] == parsed[1])
        #expect(parsed[1] == parsed[2])
    }
}
