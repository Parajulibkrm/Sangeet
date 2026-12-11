import AppKit
import CryptoKit
import ImageIO
import Synchronization

actor ImageCache {
    static let shared = ImageCache(directory: URL.cachesDirectory.appending(path: "com.sangeet.imagecache", directoryHint: .isDirectory), session: ImageCache.makeImageSession())

    static func makeImageSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: configuration)
    }

    private let memory: Mutex<NSCache<NSString, NSImage>>
    private let directory: URL
    private let maxDiskSize: Int64
    private let session: URLSession
    private var bytesSinceTrim: Int64 = 0
    private var images: [String: Task<NSImage?, Never>] = [:]
    private var downloads: [URL: Task<Data?, Never>] = [:]

    init(directory: URL, maxDiskSize: Int64 = 100 * 1024 * 1024, session: URLSession = ImageCache.makeImageSession()) {
        let memory = NSCache<NSString, NSImage>()
        memory.countLimit = 48
        memory.totalCostLimit = 8 * 1024 * 1024
        self.memory = Mutex(memory)
        self.directory = directory
        self.maxDiskSize = maxDiskSize
        self.session = session
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Task.detached(priority: .utility) { Self.trim(directory, to: maxDiskSize) }
    }

    nonisolated func cachedImage(for url: URL, targetSize: CGSize? = nil) -> NSImage? {
        self.memory.withLock { $0.object(forKey: Self.key(url, targetSize) as NSString) }
    }

    nonisolated func trimMemoryCache() {
        self.memory.withLock { $0.removeAllObjects() }
    }

    func image(for url: URL, targetSize: CGSize? = nil) async -> NSImage? {
        if let cached = self.cachedImage(for: url, targetSize: targetSize) {
            return cached
        }
        let key = Self.key(url, targetSize)
        if let existing = self.images[key] {
            return await existing.value
        }
        let task = Task { await self.load(url, targetSize: targetSize) }
        self.images[key] = task
        let image = await task.value
        self.images[key] = nil
        if let image {
            self.memory.withLock { $0.setObject(image, forKey: key as NSString, cost: Self.memoryCost(for: image)) }
        }
        return image
    }

    func prefetch(urls: [URL], targetSize: CGSize? = nil, maxConcurrent: Int = 4) async {
        var seen = Set<URL>()
        let pending = urls.filter { seen.insert($0).inserted && self.cachedImage(for: $0, targetSize: targetSize) == nil }
        await withTaskGroup(of: Void.self) { group in
            for (index, url) in pending.enumerated() {
                if index >= max(1, maxConcurrent) {
                    await group.next()
                }
                guard !Task.isCancelled else { break }
                group.addTask(priority: .utility) { _ = await self.image(for: url, targetSize: targetSize) }
            }
        }
    }

    func clearAllCaches() {
        self.memory.withLock { $0.removeAllObjects() }
        try? FileManager.default.removeItem(at: self.directory)
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    func diskCacheSize() -> Int64 {
        Self.files(in: self.directory).reduce(0) { $0 + $1.size }
    }

    nonisolated func fileURL(for url: URL) -> URL {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return self.directory.appending(path: hash)
    }

    static func trim(_ directory: URL, to limit: Int64) {
        let files = self.files(in: directory)
        var excess = files.reduce(0) { $0 + $1.size } - limit
        for file in files.sorted(by: { $0.date < $1.date }) where excess > 0 {
            if (try? FileManager.default.removeItem(at: file.url)) != nil {
                excess -= file.size
            }
        }
    }

    private func load(_ url: URL, targetSize: CGSize?) async -> NSImage? {
        let file = self.fileURL(for: url)
        if FileManager.default.fileExists(atPath: file.path),
           let image = await Self.decode(fileURL: file, targetSize: targetSize)
        {
            return image
        }
        guard let data = await self.download(url, to: file) else { return nil }
        return await Self.decode(data, targetSize: targetSize)
    }

    private func download(_ url: URL, to file: URL) async -> Data? {
        if let existing = self.downloads[url] {
            return await existing.value
        }
        let task = Task.detached(priority: .userInitiated) { [session] () -> Data? in
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse).map({ (200 ..< 300).contains($0.statusCode) }) ?? true
            else { return nil }
            try? data.write(to: file, options: .atomic)
            return data
        }
        self.downloads[url] = task
        let data = await task.value
        self.downloads[url] = nil
        if let data {
            self.recordWrite(Int64(data.count))
        }
        return data
    }

    private func recordWrite(_ size: Int64) {
        self.bytesSinceTrim += size
        guard self.bytesSinceTrim >= self.maxDiskSize / 20 else { return }
        self.bytesSinceTrim = 0
        let directory = self.directory
        let limit = self.maxDiskSize
        Task.detached(priority: .utility) { Self.trim(directory, to: limit) }
    }

    private static func maxPixelSize(for targetSize: CGSize?) -> Double {
        if let targetSize {
            min(max(targetSize.width, targetSize.height) * 2, 640)
        } else {
            512
        }
    }

    private static func key(_ url: URL, _ targetSize: CGSize?) -> String {
        "\(url.absoluteString)@\(Int(Self.maxPixelSize(for: targetSize)))"
    }

    private static func memoryCost(for image: NSImage) -> Int {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let cost = cgImage.bytesPerRow * cgImage.height
            if cost > 0 { return cost }
        }
        if let representation = image.representations.first as? NSBitmapImageRep {
            let cost = representation.bytesPerRow * representation.pixelsHigh
            if cost > 0 { return cost }
        }
        return Int(image.size.width * image.size.height * 4)
    }

    private static func decode(fileURL file: URL, targetSize: CGSize?) async -> NSImage? {
        let maxPixelSize = Self.maxPixelSize(for: targetSize)
        return await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return nil
            }
            return Self.decode(source: source, maxPixelSize: maxPixelSize)
        }.value
    }

    private static func decode(_ data: Data, targetSize: CGSize?) async -> NSImage? {
        let maxPixelSize = Self.maxPixelSize(for: targetSize)
        return await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: NSNumber(value: false)] as CFDictionary) else {
                return nil
            }
            return Self.decode(source: source, maxPixelSize: maxPixelSize)
        }.value
    }

    private static func decode(source: CGImageSource, maxPixelSize: Double) -> NSImage? {
        if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: NSNumber(value: true),
            kCGImageSourceShouldCacheImmediately: NSNumber(value: true),
            kCGImageSourceCreateThumbnailWithTransform: NSNumber(value: true),
            kCGImageSourceThumbnailMaxPixelSize: NSNumber(value: maxPixelSize),
        ] as CFDictionary) {
            return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private struct CachedFile {
        let url: URL
        let date: Date
        let size: Int64
    }

    private static func files(in directory: URL) -> [CachedFile] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys), let date = values.contentModificationDate, let size = values.fileSize else { return nil }
            return CachedFile(url: url, date: date, size: Int64(size))
        }
    }
}
