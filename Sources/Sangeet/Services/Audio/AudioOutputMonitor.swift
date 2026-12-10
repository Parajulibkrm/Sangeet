import CoreAudio
import Foundation
import os

/// Auto-pauses playback when the default output device changes away from
/// headphones (Bluetooth / USB / wired 3.5mm) to the built-in speakers.
///
/// The pure route-change decision lives in `shouldPauseOnRouteChange`
/// so it can be unit-tested without touching real audio hardware.
@MainActor
final class AudioOutputMonitor {
    static let shared = AudioOutputMonitor()

    /// Set to `false` (e.g. from a Settings toggle) to stop auto-pausing
    /// without uninstalling the CoreAudio listeners.
    var isEnabled: Bool = true

    nonisolated private static let logger = Logger(
        subsystem: "com.sertacozercan.Kaset",
        category: "AudioOutputMonitor"
    )

    /// `kAudioDevicePropertyDataSource` value (`'hdpn'`) reported while
    /// wired headphones are plugged into the built-in output.
    nonisolated private static let wiredHeadphonesDataSource: UInt32 = 0x6864_706E

    private var onDisconnectPause: (@MainActor () -> Void)?
    private var lastOutputDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var lastTransportType: UInt32 = 0
    private var lastWasWiredHeadphones: Bool = false
    private var listenerBlock: AudioObjectPropertyListenerBlock?
    private var dataSourceListenerBlocks: [AudioObjectPropertyListenerBlock] = []
    private var dataSourceDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var isStarted = false

    func start(onHeadphonesDisconnected: @escaping @MainActor () -> Void) {
        self.onDisconnectPause = onHeadphonesDisconnected

        // Never touch audio hardware from unit tests.
        guard !(UITestConfig.isRunningUnitTests && !UITestConfig.isUITestMode) else { return }
        guard !self.isStarted else { return }

        let snapshot = Self.currentOutputSnapshot()
        self.lastOutputDeviceID = snapshot.deviceID
        self.lastTransportType = snapshot.transportType
        self.lastWasWiredHeadphones = snapshot.isWiredHeadphones
        self.isStarted = true

        self.listenerBlock = Self.installDefaultOutputDeviceListener { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleDefaultOutputDeviceChanged()
            }
        }
        self.syncDataSourceListener()

        if self.listenerBlock == nil {
            Self.logger.warning("Failed to register the default-output CoreAudio listener.")
        }
    }

    func stop() {
        self.isStarted = false

        if let listenerBlock = self.listenerBlock {
            Self.removeDefaultOutputDeviceListener(listenerBlock)
            self.listenerBlock = nil
        }
        self.removeDataSourceListeners()

        self.onDisconnectPause = nil
        self.lastOutputDeviceID = kAudioObjectUnknown
        self.lastTransportType = 0
        self.lastWasWiredHeadphones = false
    }

    // MARK: - Route-change decision (pure, unit-testable)

    /// Returns `true` when headphones were disconnected:
    /// - Bluetooth / Bluetooth LE / USB was the previous output and the new
    ///   output is the built-in speakers, or
    /// - wired headphones were the previous data source and no longer are.
    ///
    /// Plugging headphones in, or switching between two external devices,
    /// returns `false`.
    nonisolated static func shouldPauseOnRouteChange(
        previousTransport: UInt32,
        previousWasWiredHeadphones: Bool,
        newTransport: UInt32,
        newIsWiredHeadphones: Bool
    ) -> Bool {
        if previousWasWiredHeadphones && !newIsWiredHeadphones {
            return true
        }

        let previousWasExternalHeadphones =
            previousTransport == kAudioDeviceTransportTypeBluetooth
            || previousTransport == kAudioDeviceTransportTypeBluetoothLE
            || previousTransport == kAudioDeviceTransportTypeUSB
        let newIsBuiltInSpeakers =
            newTransport == kAudioDeviceTransportTypeBuiltIn && !newIsWiredHeadphones

        return previousWasExternalHeadphones && newIsBuiltInSpeakers
    }

    // MARK: - CoreAudio change handling (main actor)

    private func handleDefaultOutputDeviceChanged() {
        guard self.isStarted else { return }

        let snapshot = Self.currentOutputSnapshot()
        self.evaluateRouteChange(snapshot: snapshot)
        self.syncDataSourceListener()
    }

    private func handleDataSourceChanged() {
        guard self.isStarted else { return }

        let snapshot = Self.currentOutputSnapshot()
        self.evaluateRouteChange(snapshot: snapshot)
        self.syncDataSourceListener()
    }

    private func evaluateRouteChange(
        snapshot: (deviceID: AudioDeviceID, transportType: UInt32, isWiredHeadphones: Bool)
    ) {
        let shouldPause = Self.shouldPauseOnRouteChange(
            previousTransport: self.lastTransportType,
            previousWasWiredHeadphones: self.lastWasWiredHeadphones,
            newTransport: snapshot.transportType,
            newIsWiredHeadphones: snapshot.isWiredHeadphones
        )

        self.lastOutputDeviceID = snapshot.deviceID
        self.lastTransportType = snapshot.transportType
        self.lastWasWiredHeadphones = snapshot.isWiredHeadphones

        guard self.isEnabled, shouldPause else { return }
        Self.logger.info("Headphones disconnected; auto-pausing playback.")
        self.onDisconnectPause?()
    }

    /// Attaches a `kAudioDevicePropertyDataSource` listener while the
    /// built-in output device is the default output, so a wired-headphone
    /// unplug (which does not change the output device ID) is still caught.
    private func syncDataSourceListener() {
        let isBuiltInOutput =
            self.lastOutputDeviceID != kAudioObjectUnknown
            && self.lastTransportType == kAudioDeviceTransportTypeBuiltIn
        guard isBuiltInOutput else {
            self.removeDataSourceListeners()
            return
        }
        // Already attached to this device; a failed registration leaves
        // the device ID recorded, so retries do not repeat per callback.
        guard self.dataSourceDeviceID != self.lastOutputDeviceID else { return }

        self.removeDataSourceListeners()
        self.dataSourceDeviceID = self.lastOutputDeviceID
        self.dataSourceListenerBlocks = Self.installDataSourceListeners(
            deviceID: self.lastOutputDeviceID
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleDataSourceChanged()
            }
        }
        if self.dataSourceListenerBlocks.isEmpty {
            Self.logger.warning("Failed to register the data-source CoreAudio listener.")
        }
    }

    private func removeDataSourceListeners() {
        guard self.dataSourceDeviceID != kAudioObjectUnknown,
              !self.dataSourceListenerBlocks.isEmpty
        else {
            self.dataSourceListenerBlocks = []
            self.dataSourceDeviceID = kAudioObjectUnknown
            return
        }

        Self.removeDataSourceListeners(
            deviceID: self.dataSourceDeviceID,
            blocks: self.dataSourceListenerBlocks
        )
        self.dataSourceListenerBlocks = []
        self.dataSourceDeviceID = kAudioObjectUnknown
    }

    // MARK: - Nonisolated CoreAudio helpers
    //
    // Installed from `nonisolated` helpers so the CoreAudio listener blocks
    // never inherit `@MainActor` isolation. The blocks only hop back to the
    // main actor via `Task { @MainActor in ... }`.

    nonisolated private static func currentOutputSnapshot()
        -> (deviceID: AudioDeviceID, transportType: UInt32, isWiredHeadphones: Bool)
    {
        guard let deviceID = Self.readUInt32(
            AudioObjectID(kAudioObjectSystemObject),
            kAudioHardwarePropertyDefaultOutputDevice,
            scope: kAudioObjectPropertyScopeGlobal
        ), deviceID != kAudioObjectUnknown else {
            return (kAudioObjectUnknown, 0, false)
        }

        let transportType = Self.readUInt32(
            deviceID,
            kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        let isWiredHeadphones =
            transportType == kAudioDeviceTransportTypeBuiltIn
            && Self.dataSourceID(for: deviceID) == Self.wiredHeadphonesDataSource

        return (deviceID, transportType, isWiredHeadphones)
    }

    nonisolated private static func installDefaultOutputDeviceListener(
        onChange: @escaping @Sendable () -> Void
    ) -> AudioObjectPropertyListenerBlock? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
        return status == noErr ? block : nil
    }

    nonisolated private static func removeDefaultOutputDeviceListener(
        _ block: @escaping AudioObjectPropertyListenerBlock
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            DispatchQueue.main,
            block
        )
    }

    nonisolated private static func installDataSourceListeners(
        deviceID: AudioDeviceID,
        onChange: @escaping @Sendable () -> Void
    ) -> [AudioObjectPropertyListenerBlock] {
        var blocks: [AudioObjectPropertyListenerBlock] = []

        // The data-source control lives on the output scope on most
        // hardware but is reported on the global scope on some; register
        // for both. Duplicate callbacks are harmless: the second one
        // compares equal transports and does not pause again.
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                onChange()
            }
            let status = AudioObjectAddPropertyListenerBlock(
                deviceID,
                &address,
                DispatchQueue.main,
                block
            )
            if status == noErr {
                blocks.append(block)
            }
        }

        return blocks
    }

    nonisolated private static func removeDataSourceListeners(
        deviceID: AudioDeviceID,
        blocks: [AudioObjectPropertyListenerBlock]
    ) {
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )
            for block in blocks {
                AudioObjectRemovePropertyListenerBlock(
                    deviceID,
                    &address,
                    DispatchQueue.main,
                    block
                )
            }
        }
    }

    nonisolated private static func dataSourceID(for deviceID: AudioDeviceID) -> UInt32? {
        for scope in [kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeGlobal] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: scope,
                mElement: kAudioObjectPropertyElementMain
            )

            // The data source is reported as an array of UInt32 item IDs;
            // the first element is the currently selected source.
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr,
                  size >= UInt32(MemoryLayout<UInt32>.size)
            else { continue }

            var values = [UInt32](
                repeating: 0,
                count: Int(size) / MemoryLayout<UInt32>.size
            )
            let status = values.withUnsafeMutableBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return OSStatus(-1) }
                return AudioObjectGetPropertyData(
                    deviceID,
                    &address,
                    0,
                    nil,
                    &size,
                    UnsafeMutableRawPointer(baseAddress)
                )
            }
            if status == noErr, let first = values.first {
                return first
            }
        }
        return nil
    }

    nonisolated private static func readUInt32(
        _ objectID: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }
}
