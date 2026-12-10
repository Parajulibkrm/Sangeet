import Carbon.HIToolbox
import Foundation

enum GlobalHotkeyAction: UInt32, CaseIterable, Sendable {
    case playPause = 1
    case nextTrack = 2
    case previousTrack = 3
    case likeTrack = 4
    case toggleMiniPlayer = 5

    var keyCode: UInt32 {
        switch self {
        case .playPause: UInt32(kVK_Space)
        case .nextTrack: UInt32(kVK_RightArrow)
        case .previousTrack: UInt32(kVK_LeftArrow)
        case .likeTrack: UInt32(kVK_ANSI_L)
        case .toggleMiniPlayer: UInt32(kVK_ANSI_M)
        }
    }

    var displayShortcut: String {
        switch self {
        case .playPause: "⌃⌥Space"
        case .nextTrack: "⌃⌥→"
        case .previousTrack: "⌃⌥←"
        case .likeTrack: "⌃⌥L"
        case .toggleMiniPlayer: "⌃⌥M"
        }
    }
}

@MainActor
final class GlobalHotkeysService {
    private(set) var isRegistered = false

    private static let hotKeySignature = OSType(0x534E4754) // "SNGT"
    @MainActor fileprivate static weak var active: GlobalHotkeysService?

    private let player: PlayerService
    private let settingsManager: SettingsManager
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var observationStarted = false

    init(player: PlayerService, settingsManager: SettingsManager = .shared) {
        self.player = player
        self.settingsManager = settingsManager
    }

    func start() {
        guard !self.observationStarted else { return }
        self.observationStarted = true
        self.observe()
        if self.settingsManager.globalHotkeysEnabled {
            self.register()
        }
    }

    isolated deinit {
        self.unregister()
    }

    private func observe() {
        withObservationTracking {
            _ = self.settingsManager.globalHotkeysEnabled
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.settingsManager.globalHotkeysEnabled {
                    self.register()
                } else {
                    self.unregister()
                }
                self.observe()
            }
        }
    }

    func register() {
        guard !self.isRegistered else { return }
        guard !UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode else { return }
        Self.active = self
        if self.eventHandlerRef == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            var handlerRef: EventHandlerRef?
            let installStatus = InstallEventHandler(
                GetApplicationEventTarget(), sangeetHotKeyEventHandler, 1, &spec, nil, &handlerRef
            )
            guard installStatus == noErr else {
                Self.active = nil
                return
            }
            self.eventHandlerRef = handlerRef
        }
        let modifiers = UInt32(controlKey) | UInt32(optionKey)
        for action in GlobalHotkeyAction.allCases {
            let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: action.rawValue)
            var hotKeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                action.keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef
            )
            if status == noErr, let hotKeyRef {
                self.hotKeyRefs[action.rawValue] = hotKeyRef
            }
        }
        self.isRegistered = !self.hotKeyRefs.isEmpty
        if !self.isRegistered {
            self.unregister()
        }
    }

    func unregister() {
        for hotKeyRef in self.hotKeyRefs.values {
            UnregisterEventHotKey(hotKeyRef)
        }
        self.hotKeyRefs.removeAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if Self.active === self {
            Self.active = nil
        }
        self.isRegistered = false
    }

    func handle(_ action: GlobalHotkeyAction) {
        switch action {
        case .playPause:
            Task { [player] in await player.playPause() }
        case .nextTrack:
            Task { [player] in await player.next() }
        case .previousTrack:
            Task { [player] in await player.previous() }
        case .likeTrack:
            self.player.likeCurrentTrack()
        case .toggleMiniPlayer:
            self.player.presentation.toggleMiniPlayer()
        }
    }

}

// A C function pointer can only be formed from a free function (not a method),
// so the Carbon callback lives at file scope and hops to the MainActor service.
private func sangeetHotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == OSType(0x534E4754),
          let action = GlobalHotkeyAction(rawValue: hotKeyID.id)
    else { return OSStatus(eventNotHandledErr) }
    Task { @MainActor in
        GlobalHotkeysService.active?.handle(action)
    }
    return OSStatus(noErr)
}
