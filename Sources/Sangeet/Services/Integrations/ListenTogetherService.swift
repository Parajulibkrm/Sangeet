import Foundation
import Observation

@MainActor
@Observable
final class ListenTogetherService {
    enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case reconnecting
    }

    private enum SessionEnd {
        case done(String?)
        case refused(String)
        case dropped
    }

    private static let displayNameKey = "settings.listenTogetherDisplayName"
    private static let serverURLKey = "settings.listenTogetherServerURL"

    static let shared = ListenTogetherService()

    var phase: Phase = .idle
    var roomCode: String?
    var youID: String = ""
    var hostID: String = ""
    var members: [JamMember] = []
    var guestsCanControl: Bool = false
    var guestsCanQueue: Bool = true
    var queueOrder: JamQueueOrder = .added
    var displayName: String = "" {
        didSet {
            UserDefaults.standard.set(self.displayName, forKey: Self.displayNameKey)
        }
    }

    var serverURL: String = ListenTogetherConstants.defaultServerURL {
        didSet {
            UserDefaults.standard.set(self.serverURL, forKey: Self.serverURLKey)
        }
    }

    var pendingJoinCode: String = ""
    var errorMessage: String?
    var noticeMessage: String?
    var queueAttribution: [UUID: JamQueueEntry] = [:]

    @ObservationIgnored private var playerService: PlayerService?
    @ObservationIgnored private var accountService: AccountService?
    @ObservationIgnored private let webSocketSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    @ObservationIgnored private var webSocketTask: URLSessionWebSocketTask?
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var hostSyncTask: Task<Void, Never>?
    @ObservationIgnored private var clockPingTask: Task<Void, Never>?
    @ObservationIgnored private var connectionGeneration = UUID()
    @ObservationIgnored private var userRequestedLeave = false
    @ObservationIgnored private var isCreator = false
    @ObservationIgnored private var welcomed = false
    @ObservationIgnored private var clockOffsetMs: Int64 = 0
    @ObservationIgnored private var bestRTTMs: Int64 = Int64.max
    @ObservationIgnored private var lastMessageAt = Date()
    @ObservationIgnored private var lastRemoteTick: (JamTick, Date)?
    @ObservationIgnored private var lastGuestLoadedVideoId: String?
    @ObservationIgnored private var guestLoadStartedAt: Date?
    @ObservationIgnored private var estimatedLoadSeconds: TimeInterval = 0.8
    @ObservationIgnored private var sentSignature: UInt64 = 0
    @ObservationIgnored private var sentFrom: Int = 0
    @ObservationIgnored private var lastSentTick: JamTick?
    @ObservationIgnored private var lastSentAt = Date()
    @ObservationIgnored private var playNextEntryID: String?

    init() {
        self.displayName = UserDefaults.standard.string(forKey: Self.displayNameKey) ?? ""
        if let environmentURL = ProcessInfo.processInfo.environment["YTM_JAM_SERVER"],
           !environmentURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            self.serverURL = environmentURL
        } else if let savedURL = UserDefaults.standard.string(forKey: Self.serverURLKey),
                  !savedURL.isEmpty
        {
            self.serverURL = savedURL
        } else {
            self.serverURL = ListenTogetherConstants.defaultServerURL
        }
    }

    var isActive: Bool {
        self.phase != .idle
    }

    var isHost: Bool {
        guard self.isActive else { return false }
        return self.welcomed ? self.youID == self.hostID : self.isCreator
    }

    var isGuest: Bool {
        self.isActive && !self.isHost
    }

    var shareURL: String? {
        self.roomCode.map(ListenTogetherConstants.shareLink(for:))
    }

    var hostName: String? {
        self.members.first { $0.id == self.hostID }?.name
    }

    func configure(playerService: PlayerService, accountService: AccountService) {
        self.playerService = playerService
        self.accountService = accountService
    }

    func startRoom() {
        self.leaveRoom()
        self.beginConnection(code: ListenTogetherConstants.generateCode(), create: true)
    }

    func joinRoom(code rawCode: String) {
        guard let code = ListenTogetherConstants.normalizeCode(rawCode) else {
            self.errorMessage = "Codes are 6 letters and numbers"
            return
        }
        self.leaveRoom()
        self.beginConnection(code: code, create: false)
    }

    func leaveRoom() {
        let wasHost = self.isHost
        let wasActive = self.isActive
        self.userRequestedLeave = true
        self.connectionGeneration = UUID()

        let socket = self.webSocketTask
        self.connectionTask?.cancel()
        self.connectionTask = nil
        self.hostSyncTask?.cancel()
        self.hostSyncTask = nil
        self.clockPingTask?.cancel()
        self.clockPingTask = nil
        self.webSocketTask = nil

        if let socket, wasActive {
            Task { [socket] in
                if wasHost {
                    try? await socket.send(.string(JamClientMessage.encodeEnd()))
                }
                try? await socket.send(.string(JamClientMessage.encodeBye()))
                socket.cancel(with: .normalClosure, reason: nil)
            }
        } else {
            socket?.cancel(with: .normalClosure, reason: nil)
        }

        self.resetSessionState()
        self.errorMessage = nil
        self.noticeMessage = nil
    }

    func setGuestPermissions(control: Bool, queue: Bool) {
        self.guestsCanControl = control
        self.guestsCanQueue = queue
        guard self.isHost,
              let text = JamClientMessage.encodeControl(on: control, queue: queue)
        else { return }
        self.sendText(text)
    }

    func setQueueOrder(_ order: JamQueueOrder) {
        self.queueOrder = order
        if order == .byListener {
            self.reorderUpcoming()
        }
    }

    func resetServerURL() {
        self.serverURL = ListenTogetherConstants.defaultServerURL
    }

    func clearNotice() {
        self.noticeMessage = nil
    }

    func clearError() {
        self.errorMessage = nil
    }

    func openRoomLink(code: String) {
        let normalized = ListenTogetherConstants.normalizeCode(code)
        self.pendingJoinCode = normalized ?? code
        self.errorMessage = nil
        if self.isActive, let currentCode = self.roomCode, currentCode != self.pendingJoinCode {
            self.noticeMessage = "Leave your current room before joining another room."
        }
    }

    func requestAdd(_ song: Song) {
        guard let playerService = self.playerService else { return }

        if self.isGuest {
            guard self.guestsCanQueue else {
                self.noticeMessage = "The host turned off adding songs"
                return
            }
            guard self.waitingCount(for: self.youID) < ListenTogetherConstants.guestWaitingCap else {
                self.noticeMessage = "Your queue is full (\(ListenTogetherConstants.guestWaitingCap)). Add another song once one plays."
                return
            }
            if let text = JamClientMessage.encodeRequest(.add(track: JamTrack(song: song))) {
                self.sendText(text)
            }
            self.noticeMessage = "Added \(song.title) to room queue"
            return
        }

        if self.isHost {
            self.insertHostSong(song, owner: self.youID, by: nil, isNext: false, afterJamSongs: false)
            return
        }

        playerService.appendToQueue([song])
    }

    func requestPlayNext(_ song: Song) {
        guard let playerService = self.playerService else { return }

        if self.isGuest {
            guard self.guestsCanQueue else {
                self.noticeMessage = "The host turned off adding songs"
                return
            }
            guard self.waitingCount(for: self.youID) < ListenTogetherConstants.guestWaitingCap else {
                self.noticeMessage = "Your queue is full (\(ListenTogetherConstants.guestWaitingCap)). Add another song once one plays."
                return
            }
            if let text = JamClientMessage.encodeRequest(.next(track: JamTrack(song: song))) {
                self.sendText(text)
            }
            self.noticeMessage = "Added \(song.title) to room queue"
            return
        }

        if self.isHost {
            self.insertHostSong(song, owner: self.youID, by: nil, isNext: true, afterJamSongs: false)
            return
        }

        playerService.queueEditor.insertNextInQueue([song])
    }

    func requestTogglePlayPause() {
        guard let playerService = self.playerService else { return }
        if self.isGuest {
            guard self.guestsCanControl else {
                self.noticeMessage = "Only the host can control playback"
                return
            }
            if let text = JamClientMessage.encodeRequest(.toggle) {
                self.sendText(text)
            }
            return
        }
        Task { await playerService.playPause() }
    }

    func requestSkip() {
        guard let playerService = self.playerService else { return }
        if self.isGuest {
            guard self.guestsCanControl else {
                self.noticeMessage = "Only the host can control playback"
                return
            }
            if let text = JamClientMessage.encodeRequest(.skip) {
                self.sendText(text)
            }
            return
        }
        Task { await playerService.next() }
    }

    func requestPrevious() {
        guard let playerService = self.playerService else { return }
        if self.isGuest {
            guard self.guestsCanControl else {
                self.noticeMessage = "Only the host can control playback"
                return
            }
            if let text = JamClientMessage.encodeRequest(.prev) {
                self.sendText(text)
            }
            return
        }
        Task { await playerService.previous() }
    }

    func requestSeek(to seconds: TimeInterval) {
        guard let playerService = self.playerService else { return }
        if self.isGuest {
            guard self.guestsCanControl else {
                self.noticeMessage = "Only the host can control playback"
                return
            }
            if let text = JamClientMessage.encodeRequest(.seek(pos: UInt64(max(0, seconds * 1000)))) {
                self.sendText(text)
            }
            return
        }
        Task { await playerService.seek(to: seconds) }
    }

    func requestJump(toQueueIndex index: Int) {
        guard let playerService = self.playerService else { return }
        if self.isGuest {
            guard self.guestsCanControl else {
                self.noticeMessage = "Only the host can control playback"
                return
            }
            if let text = JamClientMessage.encodeRequest(.jump(index: index)) {
                self.sendText(text)
            }
            return
        }
        Task { await playerService.playFromQueue(at: index) }
    }

    func resyncNow() {
        guard self.isGuest else { return }
        self.syncGuestPlayback(forceSeek: true)
    }

    // MARK: - Session state

    private var isUnitTestEnvironment: Bool {
        UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode
    }

    private var effectiveDisplayName: String {
        let candidates = [
            self.displayName,
            self.accountService?.currentAccount?.name ?? "",
            NSFullUserName(),
        ]
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "Guest"
    }

    private func currentUnixMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private func localDate(forServerTimestampMs timestamp: Int64) -> Date {
        let ageMs = min(max(self.currentUnixMs() + self.clockOffsetMs - timestamp, 0), 60_000)
        return Date().addingTimeInterval(-Double(ageMs) / 1000.0)
    }

    private func resetSessionState() {
        self.phase = .idle
        self.welcomed = false
        self.isCreator = false
        self.roomCode = nil
        self.youID = ""
        self.hostID = ""
        self.members = []
        self.guestsCanControl = false
        self.guestsCanQueue = true
        self.queueAttribution = [:]
        self.playNextEntryID = nil
        self.lastRemoteTick = nil
        self.lastGuestLoadedVideoId = nil
        self.guestLoadStartedAt = nil
        self.estimatedLoadSeconds = 0.8
        self.sentSignature = 0
        self.sentFrom = 0
        self.lastSentTick = nil
        self.lastSentAt = Date()
        self.clockOffsetMs = 0
        self.bestRTTMs = Int64.max
    }

    private func finishSession(message: String?) {
        let wasWelcomed = self.welcomed
        self.resetSessionState()
        self.hostSyncTask?.cancel()
        self.hostSyncTask = nil
        self.clockPingTask?.cancel()
        self.clockPingTask = nil
        self.connectionTask = nil
        if let message {
            if wasWelcomed {
                self.noticeMessage = message
            } else {
                self.errorMessage = message
            }
        }
    }

    private func beginConnection(code: String, create: Bool) {
        self.resetSessionState()
        self.userRequestedLeave = false
        let generation = UUID()
        self.connectionGeneration = generation
        self.roomCode = code
        self.isCreator = create
        self.phase = .connecting
        self.errorMessage = nil
        self.lastMessageAt = Date()

        guard !self.isUnitTestEnvironment else { return }

        self.connectionTask = Task { [weak self] in
            guard let self else { return }
            await self.runConnectionLoop(code: code, create: create, generation: generation)
        }
        self.startHostSyncLoop()
    }

    private func makeWebSocketURL(code: String, create: Bool) -> URL? {
        let base = self.serverURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var components = URLComponents(string: "\(base)/jam/\(code)")
        components?.queryItems = [
            URLQueryItem(name: "create", value: create ? "1" : "0"),
            URLQueryItem(name: "name", value: self.effectiveDisplayName),
            URLQueryItem(name: "v", value: "1"),
        ]
        return components?.url
    }

    private func runConnectionLoop(code: String, create: Bool, generation: UUID) async {
        var create = create
        var retries = 0

        while !Task.isCancelled {
            guard generation == self.connectionGeneration, !self.userRequestedLeave else { return }
            self.phase = self.welcomed ? .reconnecting : .connecting

            let startedAt = Date()
            let end = await self.runSession(code: code, create: create, generation: generation)

            guard generation == self.connectionGeneration, !self.userRequestedLeave, !Task.isCancelled else { return }

            if Date().timeIntervalSince(startedAt) > 120 {
                retries = 0
            }

            switch end {
            case let .done(message):
                self.finishSession(message: message)
                return
            case let .refused(message):
                self.finishSession(message: message)
                return
            case .dropped:
                create = false
                retries += 1
                if retries > 6 {
                    self.finishSession(message: "Lost the connection to the jam")
                    return
                }
                self.phase = .reconnecting
                try? await Task.sleep(for: .seconds(Double(2 * retries)))
            }
        }
    }

    private func runSession(code: String, create: Bool, generation: UUID) async -> SessionEnd {
        guard let url = self.makeWebSocketURL(code: code, create: create) else {
            return .dropped
        }

        let socket = self.webSocketSession.webSocketTask(with: url)
        self.webSocketTask = socket
        self.lastMessageAt = Date()
        self.bestRTTMs = Int64.max
        self.clockOffsetMs = 0
        socket.resume()

        let keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                if Task.isCancelled { break }
                guard let self, let socket = self.webSocketTask else { break }
                if Date().timeIntervalSince(self.lastMessageAt) > 60 {
                    socket.cancel(with: .normalClosure, reason: nil)
                    break
                }
                try? await socket.send(.string("ping"))
            }
        }

        defer {
            keepaliveTask.cancel()
            self.clockPingTask?.cancel()
            self.clockPingTask = nil
            if self.webSocketTask === socket {
                self.webSocketTask = nil
            }
        }

        while !Task.isCancelled, generation == self.connectionGeneration, !self.userRequestedLeave {
            do {
                let message = try await socket.receive()
                self.lastMessageAt = Date()
                switch message {
                case let .string(text):
                    if text == "pong" { continue }
                    guard let serverMessage = JamServerMessage.decode(from: text) else { continue }
                    if let end = self.handleServerMessage(serverMessage, socket: socket) {
                        return end
                    }
                case .data:
                    continue
                @unknown default:
                    continue
                }
            } catch {
                if Task.isCancelled || self.userRequestedLeave || generation != self.connectionGeneration {
                    return .done(nil)
                }
                return .dropped
            }
        }
        return .done(nil)
    }

    private func startClockSync(socket: URLSessionWebSocketTask) {
        self.clockPingTask?.cancel()
        self.clockPingTask = Task { [socket] in
            for _ in 0 ..< 5 {
                if Task.isCancelled { break }
                let clientMs = Int64(Date().timeIntervalSince1970 * 1000)
                if let text = JamClientMessage.encodePing(clientMs: clientMs) {
                    try? await socket.send(.string(text))
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func handleServerMessage(_ message: JamServerMessage, socket: URLSessionWebSocketTask) -> SessionEnd? {
        switch message {
        case .welcome(you: let you, host: let host, control: let control, queue: let queue, members: let members, state: let welcomeState, tick: let welcomeTick, now: let now):
            self.welcomed = true
            self.phase = .connected
            self.isCreator = false
            self.youID = you
            self.hostID = host
            self.guestsCanControl = control
            self.guestsCanQueue = queue
            self.members = members
            self.errorMessage = nil
            self.clockOffsetMs = now - self.currentUnixMs()
            self.sentSignature = 0
            self.startClockSync(socket: socket)
            if let welcomeState {
                self.applyState(
                    welcomeState.0,
                    receivedAt: self.localDate(forServerTimestampMs: welcomeState.1)
                )
            }
            if let welcomeTick {
                self.applyTick(
                    welcomeTick.0,
                    receivedAt: self.localDate(forServerTimestampMs: welcomeTick.1)
                )
            }
            return nil

        case .members(host: let host, members: let members):
            let promoted = self.youID != self.hostID && host == self.youID
            self.hostID = host
            self.members = members
            if promoted {
                self.sentSignature = 0
                self.noticeMessage = "You're the host now"
            }
            return nil

        case .control(on: let on, queue: let queue):
            self.guestsCanControl = on
            self.guestsCanQueue = queue
            return nil

        case .state(let state, ts: let ts):
            self.applyState(state, receivedAt: self.localDate(forServerTimestampMs: ts))
            return nil

        case .tick(let tick, ts: let ts):
            self.applyTick(tick, receivedAt: self.localDate(forServerTimestampMs: ts))
            return nil

        case .req(from: let from, name: let name, cmd: let cmd):
            self.handleHostRequest(from: from, name: name, cmd: cmd)
            return nil

        case .pong(clientMs: let clientMs, serverMs: let serverMs):
            let rtt = self.currentUnixMs() - clientMs
            if rtt >= 0 && rtt < self.bestRTTMs {
                self.bestRTTMs = rtt
                self.clockOffsetMs = serverMs - (clientMs + rtt / 2)
            }
            return nil

        case .error(code: let code, message: let message):
            let text = self.errorText(code: code, message: message)
            if code == "denied" || code == "rate" {
                self.noticeMessage = text
                return nil
            }
            return .refused(text)

        case .ended:
            return .done("The host ended the jam")
        }
    }

    private func errorText(code: String, message: String?) -> String {
        switch code {
        case "not_found":
            return "No jam with that code. Check it and try again"
        case "taken":
            return "That jam code is taken, try again"
        case "full":
            return "That jam is full"
        case "denied":
            if let message {
                if message == "Only the host can control playback" {
                    return message
                }
                if message == "The host turned off adding songs" {
                    return message
                }
                if message.caseInsensitiveCompare("only the host can do that") != .orderedSame {
                    return message
                }
            }
            return "Only the host can do that"
        case "rate":
            return "Slow down a little"
        default:
            return message ?? code
        }
    }

    private func sendText(_ text: String) {
        guard let socket = self.webSocketTask else { return }
        Task { [socket] in
            try? await socket.send(.string(text))
        }
    }

    // MARK: - Host sync

    private func startHostSyncLoop() {
        guard self.hostSyncTask == nil, !self.isUnitTestEnvironment else { return }
        self.hostSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.phase == .connected, self.welcomed {
                    if self.isHost {
                        self.hostSyncTick()
                    } else if self.isGuest, self.guestLoadStartedAt != nil {
                        self.syncGuestPlayback()
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func hostSyncTick() {
        guard let player = self.playerService, self.isHost, self.phase == .connected else { return }

        let entries = player.playbackQueue.entries
        let base: Int
        if entries.isEmpty {
            base = 0
        } else {
            let activeIndex = player.activePlaybackQueueIndex ?? player.currentIndex
            base = min(max(activeIndex, 0), entries.count - 1)
        }
        let from = max(0, base - ListenTogetherConstants.queueBeforeWindow)
        let to = min(entries.count, max(base + ListenTogetherConstants.queueAfterWindow, from))
        let window = (from < to) ? Array(entries[from ..< to]) : []
        let relativeIndex = base - from

        let tick = JamTick(
            vid: player.currentTrack?.videoId ?? "",
            pos: UInt64(max(0, player.progress * 1000)),
            playing: player.isPlaying
        )

        var hasher = Hasher()
        for entry in window {
            hasher.combine(entry.song.videoId)
            hasher.combine(self.queueAttribution[entry.id]?.id)
            hasher.combine(self.queueAttribution[entry.id]?.owner)
            hasher.combine(self.queueAttribution[entry.id]?.by)
        }
        hasher.combine(relativeIndex)
        hasher.combine(tick.vid)
        hasher.combine(tick.playing)
        let signature = UInt64(bitPattern: Int64(hasher.finalize())) | 1

        if signature != self.sentSignature {
            var byMap: [String: String] = [:]
            var ownerMap: [String: String] = [:]
            for entry in window {
                if let attribution = self.queueAttribution[entry.id] {
                    ownerMap[entry.song.videoId] = attribution.owner
                    if let by = attribution.by {
                        byMap[entry.song.videoId] = by
                    }
                }
            }
            let stateEntries: [JamQueueEntry?] = window.contains(where: { self.queueAttribution[$0.id] != nil })
                ? window.map { self.queueAttribution[$0.id] }
                : []
            let state = JamRoomState(
                queue: window.map { JamTrack(song: $0.song) },
                index: relativeIndex,
                by: byMap,
                owner: ownerMap,
                entries: stateEntries,
                vid: tick.vid,
                pos: tick.pos,
                playing: tick.playing
            )
            if let text = JamClientMessage.encodeState(state) {
                self.sendText(text)
            }
            self.sentSignature = signature
            self.sentFrom = from
            self.lastSentTick = tick
            self.lastSentAt = Date()
            return
        }

        guard player.state != .loading,
              player.state != .buffering,
              let sentTick = self.lastSentTick
        else { return }

        let expectedPosition = sentTick.position(since: self.lastSentAt)
        let actualPosition = Double(tick.pos) / 1000.0
        let elapsed = Date().timeIntervalSince(self.lastSentAt)
        if abs(expectedPosition - actualPosition) > 1.5
            || (tick.playing && elapsed >= ListenTogetherConstants.tickIntervalSeconds)
        {
            if let text = JamClientMessage.encodeTick(tick) {
                self.sendText(text)
            }
            self.lastSentTick = tick
            self.lastSentAt = Date()
        }
    }

    // MARK: - Guest sync

    private func applyState(_ state: JamRoomState, receivedAt: Date) {
        guard !self.isHost, let player = self.playerService else { return }

        let tick = JamTick(vid: state.vid, pos: state.pos, playing: state.playing)

        if state.queue.isEmpty {
            player.playbackQueue = PlaybackQueue()
            self.queueAttribution = [:]
            self.lastRemoteTick = nil
            self.lastGuestLoadedVideoId = nil
            self.guestLoadStartedAt = nil
            player.transport.stop()
            player.queueEditor.didMutate()
            return
        }

        let newEntries = state.queue.map { QueueEntry(song: $0.toSong()) }
        let clampedIndex = min(max(state.index, 0), newEntries.count - 1)
        player.playbackQueue = PlaybackQueue(entries: newEntries, currentIndex: clampedIndex)

        var attribution: [UUID: JamQueueEntry] = [:]
        if !state.entries.isEmpty && state.entries.count == state.queue.count {
            for (entry, jamEntry) in zip(newEntries, state.entries) {
                if let jamEntry {
                    attribution[entry.id] = jamEntry
                }
            }
        } else {
            for (entry, track) in zip(newEntries, state.queue) {
                let by = state.by[track.id]
                let owner = state.owner[track.id]
                if by != nil || owner != nil {
                    attribution[entry.id] = JamQueueEntry(
                        id: UUID().uuidString,
                        owner: owner ?? "",
                        by: by
                    )
                }
            }
        }
        self.queueAttribution = attribution

        player.queueEditor.didMutate()
        self.lastRemoteTick = (tick, receivedAt)
        self.syncGuestPlayback()
    }

    private func applyTick(_ tick: JamTick, receivedAt: Date) {
        guard !self.isHost else { return }
        self.lastRemoteTick = (tick, receivedAt)
        self.syncGuestPlayback()
    }

    private func syncGuestPlayback(forceSeek: Bool = false) {
        guard let player = self.playerService,
              let (tick, receivedAt) = self.lastRemoteTick,
              !tick.vid.isEmpty
        else { return }

        let entries = player.playbackQueue.entries
        guard !entries.isEmpty else { return }

        let activeIndex = player.activePlaybackQueueIndex ?? player.playbackQueue.currentIndex
        let clampedActive = min(max(activeIndex, 0), entries.count - 1)

        let entry: QueueEntry
        if entries[clampedActive].song.videoId == tick.vid {
            entry = entries[clampedActive]
        } else if let foundIndex = entries.firstIndex(where: { $0.song.videoId == tick.vid }) {
            entry = entries[foundIndex]
            player.playbackQueue.select(foundIndex)
        } else {
            return
        }

        let target = tick.position(since: receivedAt)
        let item = MusicTransport.Item(song: entry.song, entryID: entry.id, episode: nil)

        if self.lastGuestLoadedVideoId != tick.vid || player.currentTrack?.videoId != tick.vid {
            if tick.playing {
                player.transport.start(item, at: target + self.estimatedLoadSeconds, playing: true)
                self.guestLoadStartedAt = Date()
            } else {
                self.guestLoadStartedAt = nil
                player.transport.present(
                    item,
                    progress: target,
                    duration: entry.song.duration ?? 0,
                    ended: false
                )
            }
            self.lastGuestLoadedVideoId = tick.vid
            return
        }

        guard player.state != .loading, player.state != .buffering else { return }

        if let loadStartedAt = self.guestLoadStartedAt, player.isPlaying {
            let took = min(Date().timeIntervalSince(loadStartedAt), 8.0)
            self.estimatedLoadSeconds = min(max((self.estimatedLoadSeconds + took) / 2, 0.2), 4.0)
            self.guestLoadStartedAt = nil
        }

        if tick.playing && !player.isPlaying {
            player.transport.resume()
        } else if !tick.playing && player.isPlaying {
            player.transport.pause()
        }

        if forceSeek || abs(player.progress - target) > ListenTogetherConstants.maxDriftSeconds {
            Task { await player.seek(to: target) }
        }
    }

    // MARK: - Queue helpers

    private func waitingCount(for owner: String) -> Int {
        guard let player = self.playerService else { return 0 }
        let entries = player.playbackQueue.entries
        guard !entries.isEmpty else { return 0 }
        let activeIndex = player.activePlaybackQueueIndex ?? player.playbackQueue.currentIndex
        let base = min(max(activeIndex, 0), entries.count - 1)
        guard base + 1 < entries.count else { return 0 }
        return entries[(base + 1)...].count { self.queueAttribution[$0.id]?.owner == owner }
    }

    private func insertHostSong(
        _ song: Song,
        owner: String,
        by: String?,
        isNext: Bool,
        afterJamSongs: Bool
    ) {
        guard let player = self.playerService else { return }

        let wasEmpty = player.playbackQueue.entries.isEmpty
        let entry = QueueEntry(song: song)
        let jamEntry = JamQueueEntry(id: UUID().uuidString, owner: owner, by: by)
        self.queueAttribution[entry.id] = jamEntry

        if isNext {
            self.playNextEntryID = jamEntry.id
            player.playbackQueue.insertNext([entry])
        } else if afterJamSongs && !wasEmpty {
            let activeIndex = player.activePlaybackQueueIndex ?? player.playbackQueue.currentIndex
            let base = min(max(activeIndex, 0), player.playbackQueue.entries.count - 1)
            var at = self.queueOrder == .byListener
                ? player.playbackQueue.entries.count
                : base + 1
            while at < player.playbackQueue.entries.count,
                  self.queueAttribution[player.playbackQueue.entries[at].id] != nil
            {
                at += 1
            }
            var updated = player.playbackQueue.entries
            updated.insert(entry, at: min(at, updated.count))
            player.playbackQueue.replaceEntries(updated)
        } else {
            player.playbackQueue.append([entry])
        }

        player.queueEditor.didMutate()

        if self.queueOrder == .byListener {
            self.reorderUpcoming()
        }

        if wasEmpty {
            player.transport.start(
                MusicTransport.Item(song: entry.song, entryID: entry.id, episode: nil)
            )
        }
    }

    private func reorderUpcoming() {
        guard self.queueOrder == .byListener, let player = self.playerService else { return }

        let entries = player.playbackQueue.entries
        guard entries.count > 1 else { return }

        let activeIndex = player.activePlaybackQueueIndex ?? player.playbackQueue.currentIndex
        let base = min(max(activeIndex, 0), entries.count - 1)
        var from = base + 1
        guard from < entries.count else { return }

        let after = self.queueAttribution[entries[base].id]?.owner
        if let nextID = self.playNextEntryID {
            if self.queueAttribution[entries[from].id]?.id == nextID {
                from += 1
            } else {
                self.playNextEntryID = nil
            }
        }
        guard from < entries.count else { return }

        let owners = Array(entries[from...]).map { self.queueAttribution[$0.id]?.owner }
        let listeners = self.members.map(\.id)
        let order = JamQueueOrder.byListenerOrder(owners: owners, listeners: listeners, after: after)

        if order.enumerated().allSatisfy({ $0.element == $0.offset }) {
            return
        }

        let upcoming = Array(entries[from...])
        let reordered = order.map { upcoming[$0] }
        let updated = Array(entries[..<from]) + reordered
        player.playbackQueue.replaceEntries(updated)
        player.queueEditor.didMutate()
    }

    private func handleHostRequest(from: String, name: String, cmd: JamCommand) {
        guard self.isHost, let player = self.playerService else { return }

        switch cmd {
        case .add(track: let track):
            guard !(from != self.youID && self.waitingCount(for: from) >= ListenTogetherConstants.guestWaitingCap)
            else { return }
            self.insertHostSong(
                track.toSong(),
                owner: from,
                by: name,
                isNext: false,
                afterJamSongs: true
            )
            self.noticeMessage = "\(name) added \(track.title)"
        case .next(track: let track):
            guard !(from != self.youID && self.waitingCount(for: from) >= ListenTogetherConstants.guestWaitingCap)
            else { return }
            self.insertHostSong(
                track.toSong(),
                owner: from,
                by: name,
                isNext: true,
                afterJamSongs: true
            )
            self.noticeMessage = "\(name) added \(track.title)"
        case .toggle:
            Task { await player.playPause() }
        case .skip:
            Task { await player.next() }
        case .prev:
            Task { await player.previous() }
        case .seek(pos: let pos):
            Task { await player.seek(to: Double(pos) / 1000.0) }
        case .jump(index: let index):
            let result = self.sentFrom.addingReportingOverflow(index)
            if !result.overflow, player.playbackQueue.entries.indices.contains(result.partialValue) {
                let target = result.partialValue
                Task { await player.playFromQueue(at: target) }
            }
        }
    }
}
