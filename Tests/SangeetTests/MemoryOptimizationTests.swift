import AppKit
import Foundation
import Testing

@testable import Sangeet

// Serialized: several APIs under test share process-wide state (Romanizer and
// ColorExtractor caches, JSCChallengeSolver.shared), so tests must not overlap.
@Suite(.serialized)
@MainActor
struct MemoryOptimizationTests {
    // MARK: - Helpers

    /// Deterministic SplitMix64 PRNG so pseudo-random fixtures are reproducible.
    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            self.state &+= 0x9E37_79B9_7F4A_7C15
            var value = self.state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }
    }

    private func pseudorandomData(count: Int, seed: UInt64) -> Data {
        var generator = SplitMix64(seed: seed)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        while bytes.count < count {
            var value = generator.next()
            withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0.bindMemory(to: UInt8.self)) }
        }
        return Data(bytes.prefix(count))
    }

    private func sineBuffer(startIndex: Int, count: Int, frequencyHz: Double, sampleRate: Double) -> [Float] {
        (0 ..< count).map { offset in
            let index = startIndex + offset
            return Float(sin(2 * Double.pi * frequencyHz * Double(index) / sampleRate) * 0.5)
        }
    }

    private func process(_ filter: BiquadFilter, _ samples: inout [Float]) {
        samples.withUnsafeMutableBufferPointer { buffer in
            if let basePointer = buffer.baseAddress {
                filter.process(basePointer, nil, frameCount: buffer.count)
            }
        }
    }

    private func makeSolidColorImage(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage? {
        let side = 16
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return context.makeImage()
    }

    // MARK: - APICache LZFSE round-trip

    @Test
    func apiCacheLZFSECompressionRoundTripAndRawJSONData() throws {
        let cache = APICache()
        let chunk = String(repeating: "songeet-chunk-", count: 20)
        var items: [JSON] = []
        items.reserveCapacity(100)
        for index in 0 ..< 100 {
            items.append(.object([
                "index": .number(Double(index)),
                "label": .string("track-\(index)"),
                "payload": .string(chunk),
            ]))
        }
        let json: JSON = .object([
            "items": .array(items),
            "title": .string("large"),
        ])
        let data = try json.data()
        #expect(data.count > 16 * 1024)

        cache.set("large:json", json, ttl: 60)
        let fetched: JSON? = cache.get("large:json", as: JSON.self)
        #expect(fetched == json)

        cache.setRawJSONData("large:raw", data: data, ttl: 60)
        #expect(cache.getRawJSONData("large:raw") == data)
        let fetchedRaw: JSON? = cache.get("large:raw", as: JSON.self)
        #expect(fetchedRaw == json)
    }

    // MARK: - APICache byte-budget eviction

    @Test
    func apiCacheEvictsOldEntriesPastByteBudget() {
        let cache = APICache()
        let blobSize = 5 * 1024 * 1024
        let blob1 = pseudorandomData(count: blobSize, seed: 0x0123_4567_89AB_CDEF)
        let blob2 = pseudorandomData(count: blobSize, seed: 0xFEDC_BA98_7654_3210)
        #expect(blob1 != blob2)

        cache.set("blob1", blob1, ttl: 60)
        cache.set("blob2", blob2, ttl: 60)

        let evicted: Data? = cache.get("blob1", as: Data.self)
        #expect(evicted == nil)
        let kept: Data? = cache.get("blob2", as: Data.self)
        #expect(kept == blob2)
        #expect(cache.count == 1)
    }

    // MARK: - JSON deterministic traversal

    @Test
    func jsonUnboxedFirstAndAllPreserveDeterministicOrder() {
        let root: JSON = [
            "b": [
                "items": [
                    ["target": "b-first"],
                    ["target": "b-second"],
                ],
                "target": "b-direct",
            ],
            "a": [
                "deep": ["target": "a-deep"],
                "items": [
                    ["target": "a-first"],
                    ["target": "a-second"],
                ],
                "target": "a-direct",
            ],
        ]

        #expect(root.first("target") == .string("a-direct"))
        #expect(root.first("target") == root.all("target").first)
        #expect(root.all("target").compactMap(\.string) == [
            "a-direct", "a-deep", "a-first", "a-second",
            "b-direct", "b-first", "b-second",
        ])
    }

    // MARK: - BiquadFilter

    @Test
    func biquadFilterZeroDBIsPassthroughAndBoostConverges() throws {
        let band = EQBand.defaultBands[4]
        let coefficients = try #require(BiquadFilter.Coefficients(band: band, gainDB: 0, sampleRate: 44_100))
        #expect(coefficients.isPassthrough)

        let filter = BiquadFilter(band: band)
        filter.configure(gainDB: 0, sampleRate: 44_100)
        var passthroughBuffer = sineBuffer(startIndex: 0, count: 512, frequencyHz: Double(band.frequencyHz), sampleRate: 44_100)
        let originalBuffer = passthroughBuffer
        process(filter, &passthroughBuffer)
        #expect(passthroughBuffer == originalBuffer)

        filter.configure(gainDB: 6, sampleRate: 44_100)
        var inputEnergy = 0.0
        var outputEnergy = 0.0
        var allFinite = true
        for startIndex in stride(from: 0, to: 4096, by: 512) {
            var buffer = sineBuffer(startIndex: startIndex, count: 512, frequencyHz: Double(band.frequencyHz), sampleRate: 44_100)
            let input = buffer
            process(filter, &buffer)
            inputEnergy += input.reduce(0.0) { $0 + Double($1) * Double($1) }
            outputEnergy += buffer.reduce(0.0) { $0 + Double($1) * Double($1) }
            allFinite = allFinite && buffer.allSatisfy { $0.isFinite }
        }
        #expect(allFinite)
        #expect(outputEnergy > inputEnergy)
    }

    // MARK: - SyncedLyricsService

    @Test
    func syncedLyricsServiceCapsCacheAndTrimsToCurrentTrack() async {
        let service = SyncedLyricsService(providers: [])
        let line = Lyrics(text: "line", source: "test")
        for index in 0 ..< 40 {
            service.fallbackToPlainLyrics(line, videoId: "v\(index)")
        }

        service.trimCache(keeping: "v39")
        #expect(service.currentLyrics == .plain(line))

        await service.fetchLyrics(for: LyricsSearchInfo(title: "", artist: "", album: nil, duration: nil, videoId: "v39"))
        #expect(service.currentLyrics == .plain(line))

        await service.fetchLyrics(for: LyricsSearchInfo(title: "", artist: "", album: nil, duration: nil, videoId: "v0"))
        #expect(service.currentLyrics == .unavailable)

        let afterTrim = Lyrics(text: "after-trim", source: "test")
        service.fallbackToPlainLyrics(afterTrim, videoId: "v39")
        #expect(service.currentLyrics == .plain(afterTrim))
    }

    // MARK: - Romanizer

    @Test
    func romanizerCacheAndClearWorkConsistently() {
        Romanizer.clearCache()
        let first = Romanizer.romanize("こんにちは")
        #expect(first != nil)
        #expect(Romanizer.romanize("Hello world") == nil)

        Romanizer.clearCache()
        #expect(Romanizer.romanize("こんにちは") == first)
    }

    // MARK: - ColorExtractor

    @Test
    func colorExtractorExtractsAndClearsCache() throws {
        ColorExtractor.clearCache()
        let cgImage = try #require(makeSolidColorImage(red: 0.85, green: 0.12, blue: 0.12))
        let image = NSImage(cgImage: cgImage, size: NSSize(width: 16, height: 16))
        let palette = ColorExtractor.extractPalette(from: image)
        #expect(palette != .default)
        ColorExtractor.clearCache()
    }

    // MARK: - ImageCache

    @Test
    func imageCacheDeduplicatesByEffectiveMaxPixelSize() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appending(path: "MemoryOptimizationTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let cache = ImageCache(directory: tempDirectory)
        let cgImage = try #require(makeSolidColorImage(red: 0.15, green: 0.35, blue: 0.85))
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        let pngData = try #require(bitmap.representation(using: .png, properties: [:]))
        let url = try #require(URL(string: "https://example.com/memory-optimization-test.png"))
        try pngData.write(to: cache.fileURL(for: url))

        let loaded = await cache.image(for: url, targetSize: CGSize(width: 320, height: 180))
        #expect(loaded != nil)
        #expect(cache.cachedImage(for: url, targetSize: CGSize(width: 320, height: 320)) != nil)

        cache.trimMemoryCache()
        #expect(cache.cachedImage(for: url, targetSize: CGSize(width: 320, height: 180)) == nil)
    }

    // MARK: - JSCChallengeSolver

    @Test
    func jscChallengeSolverReleaseContextNowIsSafe() async {
        await JSCChallengeSolver.shared.releaseContextNow()
        // Releasing again with no context loaded must also be a safe no-op.
        await JSCChallengeSolver.shared.releaseContextNow()
    }
}
