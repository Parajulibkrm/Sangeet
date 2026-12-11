import Foundation
import JavaScriptCore

/// Solves YouTube's `n` throttling parameter and `sig` signature challenges with
/// yt-dlp's EJS solver (0.8.0) running in JavaScriptCore — no Node or yt-dlp.
///
/// The player script is preprocessed once per player version and cached on disk.
/// The JSContext is released after 10 seconds idle so its heap drops to zero
/// between songs.
actor JSCChallengeSolver {
    static let shared = JSCChallengeSolver()

    private struct Prepared: Sendable {
        let playerId: String
        let signatureTimestamp: Int
        let preparedAt: Date
    }

    private static let playerTTL: TimeInterval = 3600
    private static let failureBackoff: TimeInterval = 600
    private static let idleTimeout: Duration = .seconds(10)

    private let session: URLSession
    private var prepared: Prepared?
    private var lastFailureAt: Date?
    private var jsContext: JSContext?
    private var loadedPlayerId: String?
    private var idleTask: Task<Void, Never>?
    private var idleGeneration = 0

    init() {
        self.session = APISessionConfiguration.sharedSession
    }

    // MARK: - Public API

    /// The current player version, preprocessed and ready to solve with.
    func prepare() async throws -> (playerId: String, signatureTimestamp: Int) {
        if let prepared = self.prepared,
           Date().timeIntervalSince(prepared.preparedAt) < Self.playerTTL {
            return (prepared.playerId, prepared.signatureTimestamp)
        }
        if let lastFailureAt = self.lastFailureAt,
           Date().timeIntervalSince(lastFailureAt) < Self.failureBackoff {
            throw StreamResolutionError.solverUnavailable("the player couldn't be prepared a moment ago")
        }
        do {
            let result = try await self.prepareCurrentPlayer()
            self.prepared = result
            self.lastFailureAt = nil
            return (result.playerId, result.signatureTimestamp)
        } catch let error as StreamResolutionError {
            self.lastFailureAt = Date()
            throw error
        } catch {
            self.lastFailureAt = Date()
            throw StreamResolutionError.solverUnavailable(error.localizedDescription)
        }
    }

    /// A player has been prepared (and is still within its TTL), so solving won't
    /// wait for a download and preprocess.
    func isPrepared() async -> Bool {
        guard let prepared = self.prepared else { return false }
        return Date().timeIntervalSince(prepared.preparedAt) < Self.playerTTL
    }

    /// Solves the given `n` challenge and/or signature challenge for the current player.
    func solve(nChallenge: String?, sigChallenge: String?) async throws -> (n: String?, sig: String?) {
        guard nChallenge != nil || sigChallenge != nil else { return (nil, nil) }
        let (playerId, _) = try await self.prepare()
        do {
            let context = try self.ensureContext(playerId: playerId)
            defer { self.scheduleIdleCleanup() }

            var solvedN: String?
            var solvedSig: String?
            if let nChallenge {
                solvedN = try Self.callSolverFunction(context, name: "n", input: nChallenge)
                    ?? self.solveViaJSC(context, playerId: playerId, kind: "n", input: nChallenge)
            }
            if let sigChallenge {
                solvedSig = try Self.callSolverFunction(context, name: "sig", input: sigChallenge)
                    ?? self.solveViaJSC(context, playerId: playerId, kind: "sig", input: sigChallenge)
            }
            return (solvedN, solvedSig)
        } catch let error as StreamResolutionError {
            throw error
        } catch {
            throw StreamResolutionError.solverUnavailable("\(error.localizedDescription) (player \(playerId))")
        }
    }

    // MARK: - Player preparation

    private func prepareCurrentPlayer() async throws -> Prepared {
        let iframe = try await self.fetchText("https://www.youtube.com/iframe_api")
        guard let playerId = Self.playerId(from: iframe) else {
            throw StreamResolutionError.solverUnavailable("no player version in iframe_api")
        }
        let dir = Self.ejsCacheDirectory
        let scriptFile = dir.appendingPathComponent("\(playerId).js")
        let stsFile = dir.appendingPathComponent("\(playerId).sts")

        if let cachedSts = try? String(contentsOf: stsFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let sts = Int(cachedSts),
           FileManager.default.fileExists(atPath: scriptFile.path) {
            return Prepared(playerId: playerId, signatureTimestamp: sts, preparedAt: Date())
        }

        let baseURL = "https://www.youtube.com/s/player/\(playerId)/player_ias.vflset/en_US/base.js"
        let baseJs = try await self.fetchText(baseURL)
        guard let sts = Self.signatureTimestamp(from: baseJs) else {
            throw StreamResolutionError.solverUnavailable("no signatureTimestamp in player \(playerId)")
        }
        let (lib, core) = try Self.loadSolverScripts()
        let preprocessed = try Self.preprocess(baseJs: baseJs, lib: lib, core: core)

        // Keep only the current player: each preprocessed script is ~4 MB.
        let fileManager = FileManager.default
        if let entries = try? fileManager.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for entry in entries { try? fileManager.removeItem(at: entry) }
        }
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        try preprocessed.write(to: scriptFile, atomically: true, encoding: .utf8)
        try String(sts).write(to: stsFile, atomically: true, encoding: .utf8)
        // The loaded context (if any) holds the previous player's functions.
        if let context = self.jsContext {
            Self.collectGarbage(in: context)
        }
        self.jsContext = nil
        self.loadedPlayerId = nil
        DiagnosticsLogger.player.info("player \(playerId, privacy: .public) preprocessed")
        return Prepared(playerId: playerId, signatureTimestamp: sts, preparedAt: Date())
    }

    private func fetchText(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw StreamResolutionError.solverUnavailable("invalid URL \(urlString)")
        }
        var request = URLRequest(url: url)
        request.setValue(APISessionConfiguration.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let (data, response) = try await self.session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
            throw StreamResolutionError.solverUnavailable("HTTP \(http.statusCode) fetching \(urlString)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw StreamResolutionError.solverUnavailable("unreadable response from \(urlString)")
        }
        return text
    }

    // MARK: - JavaScriptCore

    private func ensureContext(playerId: String) throws -> JSContext {
        if let jsContext, self.loadedPlayerId == playerId {
            return jsContext
        }
        guard let context = JSContext() else {
            throw StreamResolutionError.solverUnavailable("couldn't create a JS context")
        }
        let scriptFile = Self.ejsCacheDirectory.appendingPathComponent("\(playerId).js")
        let preprocessed = try String(contentsOf: scriptFile, encoding: .utf8)
        // The preprocessed player is a function body that fills `_result`; wrap it
        // the same way EJS's own runner does, exposing the functions as `_r.n`/`_r.sig`.
        let source = "var _r = {n: null, sig: null};\n(function (_result) {\n\(preprocessed)\n})(_r);\n"
        _ = context.evaluateScript(source)
        try Self.throwIfException(context, "loading player \(playerId)")
        self.jsContext = context
        self.loadedPlayerId = playerId
        return context
    }

    /// Calls `_r.<name>(input)`; nil when that function wasn't extracted.
    private static func callSolverFunction(_ context: JSContext, name: String, input: String) throws -> String? {
        let typeValue = context.evaluateScript("typeof _r.\(name)")
        guard typeValue?.toString() == "function" else { return nil }
        let result = context.evaluateScript("_r.\(name)(\(Self.jsStringLiteral(input)))")
        try Self.throwIfException(context, "solving \(name) challenge")
        guard let result, !result.isUndefined, !result.isNull else { return nil }
        return result.toString()
    }

    /// Fallback through EJS's own `jsc` entry point with the preprocessed player,
    /// for a player whose functions the direct `_r` wrap didn't surface.
    private func solveViaJSC(_ context: JSContext, playerId: String, kind: String, input: String) throws -> String? {
        let libCoreLoaded = context.evaluateScript("typeof jsc")?.toString() == "function"
        if !libCoreLoaded {
            let (lib, core) = try Self.loadSolverScripts()
            _ = context.evaluateScript("\(lib)\nObject.assign(globalThis, lib);\n\(core)")
            try Self.throwIfException(context, "loading the EJS solver")
        }
        let scriptFile = Self.ejsCacheDirectory.appendingPathComponent("\(playerId).js")
        let preprocessed = try String(contentsOf: scriptFile, encoding: .utf8)
        let inputObject: [String: Any] = [
            "type": "preprocessed",
            "preprocessed_player": preprocessed,
            "requests": [["type": kind, "challenges": [input]]],
        ]
        let inputData = try JSONSerialization.data(withJSONObject: inputObject)
        let inputString = String(decoding: inputData, as: UTF8.self)
        let result = context.evaluateScript("JSON.stringify(jsc(\(inputString)))")
        try Self.throwIfException(context, "solving \(kind) challenge via jsc")
        guard let text = result?.toString(), let data = text.data(using: .utf8),
              let json = try? JSON(data: data) else { return nil }
        let response = json["responses"][0]
        guard response["type"].string == "result" else { return nil }
        return response["data"][input].string
    }

    /// Parses `base.js` with EJS (`jsc` type "player") and returns the standalone
    /// preprocessed solver script.
    private static func preprocess(baseJs: String, lib: String, core: String) throws -> String {
        var preprocessedResult: String?
        try autoreleasepool {
            guard let context = JSContext() else {
                throw StreamResolutionError.solverUnavailable("couldn't create a JS context")
            }
            let input: JSON = [
                "type": "player",
                "player": .string(baseJs),
                "requests": [],
                "output_preprocessed": true,
            ]
            let inputString = String(decoding: try input.data(), as: UTF8.self)
            let source = "\(lib)\nObject.assign(globalThis, lib);\n\(core)\nJSON.stringify(jsc(\(inputString)))"
            let result = context.evaluateScript(source)
            try Self.throwIfException(context, "preprocessing the player")
            guard let text = result?.toString(), let data = text.data(using: .utf8),
                  let json = try? JSON(data: data),
                  let preprocessed = json["preprocessed_player"].string else {
                throw StreamResolutionError.solverUnavailable("the solver returned no preprocessed player")
            }
            preprocessedResult = preprocessed
            Self.collectGarbage(in: context)
        }
        guard let preprocessedResult else {
            throw StreamResolutionError.solverUnavailable("the solver returned no preprocessed player")
        }
        return preprocessedResult
    }

    private static func collectGarbage(in context: JSContext) {
        JSGarbageCollect(context.jsGlobalContextRef)
    }

    private static func throwIfException(_ context: JSContext, _ action: String) throws {
        if let exception = context.exception {
            let message = exception.toString() ?? "exception"
            context.exception = nil
            throw StreamResolutionError.solverUnavailable("\(action): \(message)")
        }
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let text = String(data: data, encoding: .utf8), text.count >= 2 else {
            return "\"\""
        }
        return String(text.dropFirst().dropLast())
    }

    // MARK: - Idle cleanup

    private func scheduleIdleCleanup() {
        self.idleTask?.cancel()
        self.idleGeneration += 1
        let generation = self.idleGeneration
        self.idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTimeout)
            await self?.releaseContextIfIdle(generation: generation)
        }
    }

    private func releaseContextIfIdle(generation: Int) {
        guard generation == self.idleGeneration else { return }
        if let context = self.jsContext {
            Self.collectGarbage(in: context)
        }
        self.jsContext = nil
        self.loadedPlayerId = nil
        self.idleTask = nil
    }

    func releaseContextNow() {
        self.idleTask?.cancel()
        self.idleGeneration += 1
        if let context = self.jsContext {
            Self.collectGarbage(in: context)
        }
        self.jsContext = nil
        self.loadedPlayerId = nil
        self.idleTask = nil
    }

    // MARK: - Bundle and cache locations

    private static func loadSolverScripts() throws -> (lib: String, core: String) {
        func load(_ name: String) throws -> String {
            let candidates = [
                Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "EJS"),
                Bundle.module.url(forResource: name, withExtension: "js", subdirectory: "Resources/EJS"),
                Bundle.module.url(forResource: name, withExtension: "js"),
                Bundle.main.url(forResource: name, withExtension: "js", subdirectory: "EJS"),
                Bundle.main.url(forResource: name, withExtension: "js"),
            ]
            guard let url = candidates.compactMap({ $0 }).first else {
                throw StreamResolutionError.solverUnavailable("bundled \(name).js not found")
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
        return (try load("yt.solver.lib.min"), try load("yt.solver.core.min"))
    }

    private static var ejsCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Sangeet", isDirectory: true)
            .appendingPathComponent("ejs", isDirectory: true)
    }

    // MARK: - Player script extraction

    /// The 8-hex player ID in iframe_api's script (`player/5203c085/`), as the
    /// reference solver finds it.
    static func playerId(from iframe: String) -> String? {
        var searchStart = iframe.startIndex
        while let range = iframe.range(of: "player", range: searchStart ..< iframe.endIndex) {
            let rest = iframe[range.upperBound...].drop(while: { $0 == "\\" || $0 == "/" })
            let id = rest.prefix(8)
            if id.count == 8, id.allSatisfy({ $0.isHexDigit }),
               rest.dropFirst(8).first == "\\" || rest.dropFirst(8).first == "/" {
                return String(id)
            }
            searchStart = range.upperBound
        }
        return nil
    }

    /// `signatureTimestamp:20732` (or `sts:20732`) in the player script.
    static func signatureTimestamp(from baseJs: String) -> Int? {
        for key in ["signatureTimestamp", "sts"] {
            var searchStart = baseJs.startIndex
            while let range = baseJs.range(of: key, range: searchStart ..< baseJs.endIndex) {
                let rest = baseJs[range.upperBound...]
                    .drop(while: { $0.isWhitespace })
                if rest.first == ":" {
                    let digits = rest.dropFirst()
                        .drop(while: { $0.isWhitespace })
                        .prefix(while: { $0.isNumber })
                    if digits.count == 5, let value = Int(digits) {
                        return value
                    }
                }
                searchStart = range.upperBound
            }
        }
        return nil
    }
}
